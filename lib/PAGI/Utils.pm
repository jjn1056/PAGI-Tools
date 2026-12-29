package PAGI::Utils;

use v5.24;
use warnings;
use Carp ();
use Encode ();
use Exporter 'import';
use File::Basename ();
use File::Spec ();
use Future ();
use Future::AsyncAwait;
use overload ();
use PAGI::Exception::_Diagnostic ();
use Scalar::Util ();

our @EXPORT_OK = qw(app_home elapsed abort_after with_cleanup with_middleware);

# Point to_app errors at the caller that supplied the application.
our @CARP_NOT = qw(PAGI::Middleware PAGI::App::URLMap);

sub _decode_url_component {
    my ($bytes, $mode) = @_;
    $bytes //= '';
    $bytes =~ tr/+/ /;
    $bytes =~ s/%([0-9a-fA-F]{2})/chr hex $1/eg;
    return $bytes if $mode eq 'raw';
    my $flags = $mode eq 'strict' ? Encode::FB_CROAK : Encode::FB_DEFAULT;
    return Encode::decode('UTF-8', $bytes, $flags);
}

sub _handle_read_size {
    my ($size) = @_;
    return 128 * 1024 unless defined $size;
    Carp::croak('read_size must be a positive integer')
        unless $size =~ /\A[0-9]+\z/ && $size > 0;
    return $size;
}

sub _read_handle_bytes {
    my ($fh, $size) = @_;
    my $pos = tell($fh);
    die "tell request body: $!" if $pos < 0;
    seek($fh, 0, 0) or die "rewind request body: $!";
    my $bytes = '';
    my $n;
    while ($n = read($fh, my $chunk, $size)) { $bytes .= $chunk }
    my $error = $! unless defined $n;
    seek($fh, $pos, 0) or die "restore request body position: $!";
    die "read request body: $error" if defined $error;
    return $bytes;
}

# The timer factory must create a private, disposable timer.
async sub elapsed {
    my ($factory, %args) = @_;
    my $end = $args{until};
    unless ($end->is_ready) {
        require Future::Ready;
        my $timer = $factory->();
        my @ready = await Future::Ready::select_ready($end, timeout => $timer);
        return 1 unless @ready;
    }
    $end->get;
    return 0;
}

sub abort_after {
    my ($conn, $seconds, $code) = @_;
    require Future::IO;
    my $timer = Future::IO->sleep($seconds);
    $timer->on_done(sub { $conn->abort("gave up after ${seconds}s") });

    my $work = Future->call($code);
    $work->on_ready(sub { $timer->cancel });
    return $work;
}

sub _interrupted {
    my ($error, $reason) = @_;
    return unless defined $reason && Scalar::Util::blessed($error)
        && $error->isa('Future::Exception') && ($error->category // '') eq 'pagi.disconnected';
    my ($cause) = $error->details;
    return defined $cause && $cause eq $reason;
}

async sub with_cleanup {
    my ($conn, $work, $cleanup, $label) = @_;
    my @result;
    my $ok = eval { @result = await $work->(); 1 };
    my $error = $@;
    my $reason = $conn->disconnect_reason;
    my $failed = !$ok && !_interrupted($error, $reason);
    my $outcome = $failed ? 'failed' : defined $reason ? 'disconnected' : 'finished';

    # A routine disconnect must not hide a broken cleanup operation.
    my $cleaned = eval { await $cleanup->($outcome); 1 };
    unless ($cleaned) {
        my $cleanup_error = $@;
        die $cleanup_error unless $failed;
        $label //= 'cleanup';
        warn "$label failed: " . PAGI::Exception::_Diagnostic::text($cleanup_error);
    }
    die $error unless $ok;
    return @result;
}

sub app_home {
    my ($entry_file, @parts) = @_;
    my $home = $ENV{PAGI_HOME};
    $home = defined $entry_file ? File::Basename::dirname($entry_file) : '.'
        unless defined $home && length $home;

    $home = File::Spec->rel2abs($home);
    return @parts ? File::Spec->catfile($home, @parts) : $home;
}

sub to_app {
    my ($value) = @_;
    return $value if ref $value eq 'CODE';
    Carp::croak('app must be an application: a code reference or an object with to_app')
        unless Scalar::Util::blessed($value) && $value->can('to_app');
    my $app = $value->to_app;
    Carp::croak(ref($value) . '->to_app must return a code reference') unless ref $app eq 'CODE';
    return $app;
}

sub with_middleware {
    my ($app, @middleware) = @_;
    $app = to_app($app);
    $app = $_->wrap($app) for reverse @middleware;
    return $app;
}

# Structured values can take another path, e.g. JSON for an SSE event.
sub _string_value {
    my ($value) = @_;
    return $value unless ref $value;
    return overload::Method($value, '""') ? "$value" : undef;
}

# Common file extensions and the media types they name.
my %MEDIA_TYPE = (
    html => 'text/html', htm => 'text/html', css => 'text/css', js => 'application/javascript',
    json => 'application/json', xml => 'application/xml', txt => 'text/plain', csv => 'text/csv',
    pl => 'text/plain', md => 'text/plain', png => 'image/png', jpg => 'image/jpeg',
    jpeg => 'image/jpeg', gif => 'image/gif', svg => 'image/svg+xml', ico => 'image/x-icon',
    webp => 'image/webp', woff => 'font/woff', woff2 => 'font/woff2', ttf => 'font/ttf',
    otf => 'font/otf', eot => 'application/vnd.ms-fontobject', pdf => 'application/pdf',
    zip => 'application/zip', gz => 'application/gzip', tar => 'application/x-tar',
    mp3 => 'audio/mpeg', mp4 => 'video/mp4', webm => 'video/webm', ogg => 'audio/ogg',
    wav => 'audio/wav',
);

# The media type a name's last extension names, from the table above, or
# undef: no name, no extension, or one the table doesn't have.
sub media_type_for {
    my ($name) = @_;
    return undef unless defined $name;
    my ($extension) = $name =~ /\.([^.\/]+)\z/;
    return defined $extension ? $MEDIA_TYPE{ lc $extension } : undef;
}

# One more header, [$name, $value], on a list of them, unless one of that
# name is there already, in any case of letters. For a class adding a header
# of its own to the ones its parent prepared: yours, and what the parent
# worked out, stay the ones sent.
sub add_header_unless_present {
    my ($headers, $name, $value) = @_;
    return if grep { lc $_->[0] eq lc $name } @$headers;
    push @$headers, [$name, $value];
    return;
}

# Combine the cache dependencies from all layers without editing shared pairs.
sub merge_vary {
    my ($headers, $name) = @_;
    my (@keep, @names);
    for my $field (@$headers) {
        if (lc($field->[0]) eq 'vary') {
            push @names, split /,/, $field->[1];
        } else {
            push @keep, $field;
        }
    }
    my (%seen, @unique);
    for my $member (@names, $name) {
        $member =~ s/\A[ \t]+|[ \t]+\z//g;
        push @unique, $member if length($member) && !$seen{lc $member}++;
    }
    @$headers = (@keep, ['vary', $seen{'*'} ? '*' : join(', ', @unique)]);
    return;
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Utils - Small functions the rest of PAGI::Tools shares

=head1 SYNOPSIS

    use PAGI::Utils qw(app_home);

    my $home = app_home(__FILE__);
    my $page = app_home(__FILE__, 'index.html');

=head1 DESCRIPTION

Call these functions by their full names. You can also import
C<app_home>, C<elapsed>, C<abort_after>, C<with_cleanup> and
C<with_middleware> by name.

=head1 FUNCTIONS

=head2 app_home

    use PAGI::Utils qw(app_home);

    my $home   = app_home(__FILE__);
    my $assets = app_home(__FILE__, 'assets');
    my $css    = app_home(__FILE__, 'assets', 'site.css');

Returns an absolute path as a string. The first argument names the
file whose directory to use as the application home. Any remaining
arguments are path components to join with C<< File::Spec->catfile >>.
The file or directory need not exist.

A nonempty C<PAGI_HOME> overrides the home directory. For example,
with C<PAGI_HOME=/srv/shop>, the CSS path above is F</srv/shop/assets/site.css>.
Without an override, C<app_home()> uses the current working directory.
Use C<app_home(undef, 'index.html')> to build a path from that default.
Call it when your app loads so relative paths resolve at startup.

Use paths you choose in your application. For paths supplied by a client,
see L<PAGI::App::File>.

=head2 with_middleware

    use PAGI::Utils qw(with_middleware);
    use PAGI::Middleware::RequestId;
    use PAGI::Middleware::Runtime;

    my $app = with_middleware(
        $handler,
        PAGI::Middleware::RequestId->new,
        PAGI::Middleware::Runtime->new,
    );

Give the application first, then list the middleware in the order a
request enters it. The first layer is outermost. When the handler sends
a response, each wrapper around C<$send> sees the event in reverse order.

    Request           RequestId -> Runtime -> handler
    Response start    handler -> Runtime -> RequestId

On the way in, RequestId puts the ID in the scope and Runtime starts
its clock. On the way out, Runtime adds C<X-Runtime> and RequestId adds
C<X-Request-ID>. Run F<examples/middleware/stack.pl> to see both directions
in the server log.

Call C<with_middleware($app, @middleware)> once when building the app.
It accepts a code reference or an object with C<to_app> and returns a
code reference, even with an empty middleware list. Each middleware
object gets its inner app through L<PAGI::Middleware/wrap>. Use a fresh
instance for each position in each stack because C<wrap> sets the
instance's C<app>.

=head2 elapsed

    use PAGI::Utils qw(elapsed);
    use Future::IO;

    my $end = $conn->end_future;
    my $elapsed = await elapsed(sub { Future::IO->sleep(30) }, until => $end);

Reuse the same end signal throughout a loop. If waiting out a short
interval is acceptable, just await the sleep and check the connection
before sending again.

Uses L<Future::Ready> to borrow the end signal across intervals.
Returns a Future for true when the interval expires while the signal is
pending, false when the signal ends the wait. A ready signal skips the
factory. A failed timer or signal fails the wait. Ending the wait cancels
a pending timer. An exception from a timer cancellation hook warns and
the wait still settles. The factory must create a fresh, private timer. Never
pass a shared Future, a transaction or a middleware operation here.

=head2 abort_after

    use PAGI::Utils qw(abort_after);

    await abort_after($scope->{'pagi.connection'}, 10, sub {
        $response->call($scope, $receive, $send);
    });

Start a timer for the given number of seconds, call the code with no
arguments and return its Future. If the work finishes, fails or is
cancelled first, the timer is cancelled.

When time runs out, C<abort_after> calls C<< $conn->abort >>. An open
connection ends with reason C<app_abort>. A reader listening for
C<on_end> can wake up and release its subscription.

The deadline applies to the connection. The work can take longer.
A send already in progress can still finish or fail, and the caller
still awaits it. Give operations that can block indefinitely their own
timeouts. See L<PAGI::SSE/Set a deadline for a feed>.

=head2 with_cleanup

    use PAGI::Utils qw(with_cleanup);

    await $sse->start;
    return unless $sse->is_started;
    my $conn = $sse->connection;
    my $sub = $feed->subscribe;    # next_item supplies one text message
    my $registration = $conn->on_end(sub { $sub->stop });

    await with_cleanup($conn, async sub {
        await $sse->pipe_from($sub);
        await $sse->close if $sse->is_started;
    }, async sub ($outcome) {
        $registration->remove;
        await $sub->unsubscribe;
        warn "Feed ended early\n" if $outcome eq 'disconnected';
    });

Use this when you own a resource and releasing it takes an C<await>.
Both callbacks return Futures. C<with_cleanup> calls the first one with
no arguments. Once that work succeeds or fails, it calls the second
one exactly once and awaits it. A synchronous exception from the first
callback starts cleanup too. On success the caller gets the first
callback's results, including an empty list.

The cleanup callback receives C<finished> on success, C<disconnected>
if the connection ended abnormally, or C<failed> for an independent
error, even if the client also left. A C<pagi.disconnected> failure
counts as a disconnect only when its reason matches this connection.

Successful cleanup preserves any original failure. If cleanup fails
after success or a matching disconnect, the cleanup error reaches the
caller unchanged.
If two independent operations fail, the work error reaches the caller
and the cleanup error produces a warning. An optional fourth argument
names the cleanup operation in that warning. If the cleanup exception
cannot be converted to a string, the warning shows C<[unprintable ClassName]>.

Here C<stop> wakes an idle reader. C<with_cleanup> waits for the work
to settle even if the connection ends. Cancelling the returned Future
directly can skip or interrupt cleanup.

=head2 to_app

Returns an application code reference. Accepts a code reference directly,
or an application object whose C<to_app> returns one. Middleware and
L<PAGI::App::URLMap> use this when an app is installed.

=head2 add_header_unless_present

    PAGI::Utils::add_header_unless_present($headers, location => $url);

Adds C<[$name, $value]> to C<$headers>, a C<[[name, value], ...]> list,
unless a header of that name is there already; names are compared without
regard to case. It returns nothing. This is how a response class adds a
header of its own in C<prepare_headers>, after its parent's: a header you
gave the response, or one the parent worked out, is left as the one sent.

    sub prepare_headers ($self, $args, %prepared) {
        my $headers = $self->SUPER::prepare_headers($args, %prepared);
        PAGI::Utils::add_header_unless_present($headers, 'x-signature' => $self->sign($args));
        return $headers;
    }

=head2 merge_vary

    my @headers = @{ $event->{headers} // [] };
    PAGI::Utils::merge_vary(\@headers, 'Accept-Encoding');

Adds a request field name to the response's C<Vary> list. The caller
owns the list of pairs. The function replaces all C<Vary> fields with one,
keeping the first spelling and order of each name. C<*> wins over any
other names. The original pairs are left alone.

=head2 media_type_for

    my $type = PAGI::Utils::media_type_for('report.pdf');   # 'application/pdf'

The media type a file name's last extension names, in any case
(C<REPORT.PDF> too), from a short table of the common ones: web pages,
styles and scripts, JSON, XML, text and CSV, images, fonts, PDF, archives,
audio and video. C<undef> for a name with no extension, or one the table
doesn't have, and for no name. A name may be a path: a dot in a directory
isn't an extension. No charset is added: the name says nothing of one.

=head1 SEE ALSO

L<PAGI::Response>

=cut

package PAGI::Middleware::GZip;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny {
    min_size => 1024,
    mime_types => sub { [qw(text/html text/plain text/css text/javascript
                            application/json application/javascript application/xml)] },
};
use Compress::Raw::Zlib qw(WANT_GZIP Z_OK Z_SYNC_FLUSH Z_FINISH);
use Future::AsyncAwait;
use PAGI::Headers ();
use PAGI::Utils ();

sub BUILD {
    my ($self, $args) = @_;
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (keys %$args) {
        Carp::croak("GZip has unknown option '$name'") unless $known{$name};
    }
}

sub _no_transform {
    my ($headers) = @_;
    return grep { /(?:\A|,)[ \t]*no-transform[ \t]*(?:,|\z)/iaa }
        @{$headers->get_all('cache-control')};
}

sub _accepts_gzip {
    my ($request) = @_;
    return 0 if _no_transform($request);
    my %quality;
    for my $field (@{$request->get_all('accept-encoding')}) {
        for (split /,/, $field) {
            next unless /\A[ \t]*(gzip|identity|\*)[ \t]*
                (?:;[ \t]*q=(0(?:\.\d{0,3})?|1(?:\.0{0,3})?)[ \t]*)?\z/iaax;
            $quality{lc $1} = $2 // 1;
        }
    }
    my $gzip = $quality{gzip} // $quality{'*'} // 0;
    return $gzip > 0 && $gzip >= ($quality{identity} // 0);
}

sub _compressible {
    my ($self, $start) = @_;
    return 0 if $start->{trailers} || $start->{status} =~ /\A(?:204|205|206|304)\z/;
    my $headers = PAGI::Headers->new($start->{headers});
    my $type = $headers->content_type // return 0;
    return 0 if $type eq 'text/event-stream' || _no_transform($headers);
    # Leave ranges, already encoded bytes and byte-specific validators alone.
    for my $field (qw(content-range content-encoding content-digest repr-digest digest content-md5)) {
        return 0 if @{$headers->get_all($field)};
    }
    return 0 if grep { !m{\AW/} } @{$headers->get_all('etag')};
    for my $pattern (@{$self->mime_types}) {
        return 1 if $type eq lc $pattern;
        return 1 if $pattern =~ /\*\z/ && index($type, lc substr($pattern, 0, -1)) == 0;
    }
    return 0;
}

sub _encoder {
    my ($self, $first) = @_;
    # A terminal first event is the whole body. Streams have no known size.
    unless ($first->{more}) {
        my $size = length($first->{body} // '');
        return undef if !$size || $size < $self->min_size;
    }
    my ($encoder, $status) = Compress::Raw::Zlib::Deflate->new(
        WindowBits => WANT_GZIP, AppendOutput => 1,
    );
    die "gzip initialization failed: $status\n" unless $status == Z_OK;
    return $encoder;
}

sub _encode {
    my ($encoder, $event) = @_;
    my $out = '';
    my $status = $encoder->deflate($event->{body} // '', $out);
    die "gzip deflate failed: $status\n" unless $status == Z_OK;
    $status = $encoder->flush($out, $event->{more} ? Z_SYNC_FLUSH : Z_FINISH);
    die "gzip flush failed: $status\n" unless $status == Z_OK;
    return { %$event, body => $out };
}

sub _encoded_start {
    my ($start, $first) = @_;
    my @headers = grep { lc($_->[0]) ne 'content-length' } @{$start->{headers}};
    push @headers, ['content-encoding', 'gzip'];
    push @headers, ['content-length', length $first->{body}] unless $first->{more};
    return { %$start, headers => \@headers };
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $app = $self->app;
    return $app->($scope, $receive, $send) unless $scope->{type} eq 'http';

    my $accepted = _accepts_gzip(PAGI::Headers->new($scope->{headers}));
    my ($pending, $encoder, $started);
    my $wrapped = async sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start') {
            # An inner error handler can replace an uncommitted response.
            # Discard its state even if the new response skips compression.
            ($pending, $encoder, $started) = ();
            return await $send->($event) unless $self->_compressible($event);
            my @headers = @{$event->{headers}};
            PAGI::Utils::merge_vary(\@headers, 'Accept-Encoding');
            $event = { %$event, headers => \@headers };
            return await $send->($event) unless $accepted;
            $pending = $event;
            return;
        }

        # A file, handle or flush before the first chunk commits the
        # response to its original encoding.
        my $inline = $event->{type} eq 'http.response.body'
            && !exists $event->{file} && !exists $event->{fh};
        $encoder = $self->_encoder($event) if $pending && $inline;
        $event = _encode($encoder, $event) if $encoder && $inline;
        if ($pending) {
            my $start = $encoder ? _encoded_start($pending, $event) : $pending;
            undef $pending;
            $started = $send->($start);
        }
        # Concurrent writes must all wait behind the same start.
        await $started if $started && !$started->is_done;
        await $send->($event);
    };

    return PAGI::Utils::with_cleanup($scope->{'pagi.connection'}, sub {
        $app->($scope, $receive, $wrapped);
    }, async sub {
        # Forward a withheld start even on failure. Never invent an end.
        await $send->($pending) if $pending;
    }, 'GZip response start');
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::GZip - Compress HTTP responses one chunk at a time

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::GZip;

    my $wrapped = PAGI::Middleware::GZip->new->wrap($app);

=head1 DESCRIPTION

Wrap an HTTP application to offer gzip compression. The application keeps
writing ordinary body bytes. Run F<examples/middleware/gzip.pl> to compare
the same report sent all at once and in four batches.

The middleware reads all C<Accept-Encoding> fields. An explicit C<gzip>
preference takes precedence over C<*>. With C<gzip;q=0>, a higher
explicit preference for C<identity>, or no offer of gzip, the client
gets the application's original bytes. The middleware leaves a request
that accepts neither encoding to the application to handle.

When the representation can vary by encoding, both versions carry
C<Vary: Accept-Encoding>. Other C<Vary> names survive, including
C<Origin> from L<PAGI::Middleware::CORS>. The middleware edits a copy
of the response start so the same response can serve different clients.

=head1 CONSTRUCTOR ARGUMENTS

=head2 min_size

The minimum size in bytes for a body sent in one event. Defaults to
1024. Set it to 0 to compress even small bodies. An empty single
event stays empty.

=head2 mime_types

An array reference of media types. Defaults to C<text/html>, C<text/plain>,
C<text/css>, C<text/javascript>, C<application/json>, C<application/javascript>
and C<application/xml>. Matching ignores case and parameters. A trailing
C<*> matches any suffix.

    my $wrapped = PAGI::Middleware::GZip->new(
        min_size   => 2048,
        mime_types => ['text/*', 'application/json', 'application/x-ndjson'],
    )->wrap($app);

=head1 BUFFERED AND STREAMING RESPONSES

When gzip is an option, the middleware holds the start until it sees
the first body event. If that event completes the body, the middleware
can check C<min_size> and set C<Content-Length> to the compressed size.

If the first event has C<< more => 1 >>, compression starts immediately,
regardless of C<min_size>. Each write flushes compressed bytes to the
next layer. The final size is unknown, so C<Content-Length> is removed.
Batch very small writes when practical to reduce compression overhead.

While GZip holds the start, an inner error handler can still replace the
response. GZip decides whether to compress the replacement using its own
headers and body. Once the server accepts a start, it is too late to
replace the response.

If the application stops without sending a body or a replacement, GZip
forwards the held start and leaves the response incomplete. Send failures
propagate to the application.

=head1 WHEN COMPRESSION IS SKIPPED

Files, filehandles, partial responses, bodies with declared trailers,
already encoded responses and event streams pass through. An explicit
C<http.fullflush> before the first body event commits the original
headers. A C<no-transform> directive on either request or response
also disables compression.

A strong C<ETag> or a digest describes specific bytes. The middleware
leaves those bytes alone. A weak C<ETag> can be shared across encodings.

=head1 SEE ALSO

L<PAGI::Middleware>, L<PAGI::Response::Stream>, L<PAGI::Utils/merge_vary>,
L<Accept-Encoding in RFC 9110|https://www.rfc-editor.org/rfc/rfc9110.html#section-12.5.3>

=cut

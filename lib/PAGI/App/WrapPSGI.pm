package PAGI::App::WrapPSGI;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Class::Tiny qw(psgi_app);
use Encode ();
use Future ();
use Future::AsyncAwait;
use IO::Handle ();
use Scalar::Util ();
use URI::Escape ();
use PAGI::Request ();
use PAGI::Response::Stream ();
use PAGI::Response::Stream::Producer ();

sub BUILD {
    my ($self) = @_;
    Carp::croak('psgi_app must be a code reference') unless ref($self->psgi_app) eq 'CODE';
}

# PAGI normally supplies text, but falls back to bytes on invalid UTF-8.
# Keep those bytes only if they still describe the path after middleware.
sub _path_info {
    my ($req, $script) = @_;
    my $path = $req->path;
    if (defined $req->scope->{raw_path} && $path =~ /[^\x00-\x7F]/) {
        my $bytes = URI::Escape::uri_unescape($req->raw_path);
        if ($bytes eq $script . $path) {
            # A rewritten path can resemble the original UTF-8 octets.
            # FB_QUIET consumes the valid prefix, leaving any invalid bytes.
            my $remaining = $bytes;
            Encode::decode('UTF-8', $remaining, Encode::FB_QUIET);
            return substr($bytes, length $script) if length $remaining;
        }
    }
    return Encode::encode('UTF-8', $path);
}

sub _build_env {
    my ($self, $req, $input) = @_;
    my $script = Encode::encode('UTF-8', $req->root_path);
    my $star = $req->method eq 'OPTIONS' && $req->path eq '*';
    my $target = $star ? '*' : $req->raw_path;
    $target .= '?' . $req->query_string if length $req->query_string;

    my ($name, $port) = @{ $req->server // [] };
    ($name, $port) = ('localhost', $req->scheme eq 'https' ? 443 : 80)
        unless defined $port;
    my %env = (
        REQUEST_METHOD      => $req->method,
        SCRIPT_NAME         => $script,
        PATH_INFO           => $star ? '' : _path_info($req, $script),
        REQUEST_URI         => $target,
        QUERY_STRING        => $req->query_string,
        SERVER_PROTOCOL     => 'HTTP/' . $req->http_version,
        SERVER_NAME         => $name,
        SERVER_PORT         => $port,
        'psgi.version'      => [1, 1],
        'psgi.url_scheme'   => $req->scheme,
        'psgi.input'        => $input,
        'psgi.errors'       => \*STDERR,
        'psgi.multithread'  => 0,
        'psgi.multiprocess' => 0,
        'psgi.run_once'     => 0,
        'psgi.streaming'    => 1,
        'psgi.nonblocking'  => 0,
    );
    @env{qw(REMOTE_ADDR REMOTE_PORT)} = @{ $req->client } if $req->client;

    for my $field (@{ $req->headers->to_pairs }) {
        my ($key, $value) = @$field;
        next if $key =~ /_/;  # X_User must never supply X-User's value.
        $key =~ tr/a-z-/A-Z_/;
        next if $key eq 'TRANSFER_ENCODING';  # PAGI delivers dechunked bytes.
        if ($key eq 'CONTENT_TYPE' || $key eq 'CONTENT_LENGTH') {
            $env{$key} = $value;
            next;
        }
        $key = "HTTP_$key";
        $env{$key} = exists $env{$key} ? "$env{$key}, $value" : $value;
    }

    # Plack uses CONTENT_LENGTH to decide how much of psgi.input to read.
    unless (exists $env{CONTENT_LENGTH}) {
        seek($input, 0, 2) or die "seek request body: $!";
        my $size = tell($input);
        die "tell request body: $!" if $size < 0;
        seek($input, 0, 0) or die "rewind request body: $!";
        $env{CONTENT_LENGTH} = $size if $size;
    }
    return \%env;
}

package PAGI::App::WrapPSGI::_Writer {
    sub write { push @{ $_[0]{chunks} }, $_[1]; return 1 }
    sub close { $_[0]{closed} = 1; return }
}

# Both callback forms must finish synchronously. No PAGI send until
# the callback returns, even if it already closed its writer.
sub _collect_response {
    my ($callback, $result) = @_;
    my $writer;
    $callback->(sub {
        my ($response) = @_;
        if (@$response == 3) {
            $$result = $response;
            return;
        }
        my $chunks = [];
        $$result = [@$response, $chunks];
        $writer = bless { chunks => $chunks }, 'PAGI::App::WrapPSGI::_Writer';
        return $writer;
    });
    die "PSGI application did not provide a response\n" unless defined $$result;
    die "PSGI application did not close its writer\n" if $writer && !$writer->{closed};
}

package PAGI::App::WrapPSGI::_Handle {
    use constant _READ_SIZE => 64 * 1024;

    sub next_item {
        my ($self) = @_;
        local $/ = \_READ_SIZE;
        my $fh = $self->{fh};
        # Older Perls can set $! on a failed getline but clear the handle's error flag.
        local $! = 0;
        my $chunk = $fh->getline;
        die "read PSGI response body: $!"
            if !defined $chunk && Scalar::Util::openhandle($fh) && ($! || $fh->error);
        return Future->done($chunk);
    }

    sub close {
        my ($self) = @_;
        $self->{fh}->close;
        return Future->done;
    }
}

sub _response {
    my ($self, $result) = @_;
    my $res;
    local $@;
    my $stream = eval {
        if (ref $result eq 'CODE') {
            _collect_response($result, \$res);
        } else {
            $res = $result;
        }
        my ($status, $headers, $body) = @$res;
        if (ref $body ne 'ARRAY') {
            die "PSGI body must be an array or a handle\n" if ref $body eq 'CODE';
            $body = bless { fh => $body }, 'PAGI::App::WrapPSGI::_Handle';
        }
        PAGI::Response::Stream->new(
            status  => $status,
            headers => $headers,
            body    => PAGI::Response::Stream::Producer->from_items($body),
        );
    };
    return $stream if defined $stream;

    # A callback can hand us a handle and then die. Stream owns cleanup
    # only after construction succeeds and we call it.
    my $error = $@;
    my $body = ref $res eq 'ARRAY' ? $res->[2] : undef;
    eval { $body->close } if defined $body && ref $body ne 'ARRAY' && ref $body ne 'CODE';
    die $error;
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    Carp::croak('WrapPSGI requires an http scope') unless $scope->{type} eq 'http';

    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $input = await $req->body_handle;
    my $env = $self->_build_env($req, $input);
    my $res = $self->psgi_app->($env);
    await $self->_response($res)->call($scope, $receive, $send);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::App::WrapPSGI - Mount a synchronous PSGI application under PAGI

=head1 SYNOPSIS

    use v5.40;
    use PAGI::App::Healthcheck;
    use PAGI::App::URLMap;
    use PAGI::App::WrapPSGI;

    sub application ($psgi_app) {
        my $map = PAGI::App::URLMap->new;
        $map->mount('/health' => PAGI::App::Healthcheck->new);
        $map->mount('/legacy' => PAGI::App::WrapPSGI->new(psgi_app => $psgi_app));
        return $map->to_app;
    }

=head1 DESCRIPTION

Pass an existing L<PSGI> application coderef to C<new(psgi_app =E<gt> $app)>.
Mount the result with L<PAGI::App::URLMap> or call C<to_app> to serve it
directly. This adapter accepts HTTP scopes only. A URLMap mount matches a
path prefix across protocols, so dispatch other protocols separately.

The PSGI application runs synchronously in the PAGI worker. Blocking work
such as a database query or a file read holds up other requests there.
See F<examples/app/psgi-bridge.pl> for a runnable example.

=head1 REQUESTS

Each call gets a fresh environment. L<PAGI::Request/body_handle> collects
the complete upload before the application runs and provides C<psgi.input>
as a seekable binary handle at byte zero. An interrupted upload fails
before dispatch. The body is held in memory by default. Wrap the adapter
with L<PAGI::Middleware::BodyLimit> to cap the upload size.

For C<GET /legacy/orders/a%2Fb?tag=a+b> in the example above, the app sees

    SCRIPT_NAME    /legacy
    PATH_INFO      /orders/a/b
    REQUEST_URI    /legacy/orders/a%2Fb?tag=a+b
    QUERY_STRING   tag=a+b

C<SCRIPT_NAME> and C<PATH_INFO> are bytes. An exact mount gives C</> as
C<PATH_INFO>. For C<OPTIONS *> at the root it is empty. C<REQUEST_URI> keeps
the full raw path and query. If the server omitted the raw path, the request
reconstructs it using UTF-8.

=head2 Request header names

WrapPSGI skips request headers whose names contain an underscore when
building the PSGI environment. For example, C<X_User> and C<X-User> would
both map to C<HTTP_X_USER>. Only C<X-User> reaches the PSGI app. If your
client or proxy sends C<X_User>, change it to send C<X-User>. Your PSGI
code can keep reading C<< $env->{HTTP_X_USER} >>. This rule also applies
when C<X_User> arrives alone. The original PAGI request headers and the
app's response headers are unaffected by this rule.

Content-Type and Content-Length use C<CONTENT_TYPE> and C<CONTENT_LENGTH>.
PAGI has already removed chunk framing, so the adapter omits
C<HTTP_TRANSFER_ENCODING>. When a nonempty body arrives without a
Content-Length, the adapter sets C<CONTENT_LENGTH> to its byte count.
Repeated ordinary fields such as Accept are joined in order with a comma
and a space. The PAGI server supplies one normalized Cookie field.

=head2 Server settings

The listener supplies C<SERVER_NAME> and C<SERVER_PORT>. For a Unix socket
or an absent listener these default to C<localhost> and port 80 for HTTP
or 443 for HTTPS. A supplied Host stays in C<HTTP_HOST>.

The adapter advertises PSGI 1.1 with C<psgi.streaming> true and
C<psgi.nonblocking> false. C<psgi.errors> goes to STDERR. The flags
C<psgi.run_once>, C<psgi.multithread> and C<psgi.multiprocess> are false.
These defaults assume a single worker. They cannot tell a PSGI app how many
workers the deployment actually runs.

=head1 RESPONSES

Return a standard C<[$status, $headers, $body]> or a callback that
responds before it returns. The callback may supply the triple or obtain
a writer with C<< $respond->([$status, $headers]) >>. Writes accumulate
in memory. Close the writer before returning. Returning without responding
or leaving the writer open fails the request before any headers go out.
Application exceptions propagate to the surrounding PAGI stack.

Use an array of byte strings or a handle supporting C<getline> and C<close>
as the body. L<PAGI::Response::Stream> preserves separate response fields
such as Set-Cookie and waits for each send before reading more. A coderef
in the body slot is unsupported.

Handing over a handle transfers responsibility for closing it, even if
the callback then dies. The stream closes it on completion, disconnect or
failure. Cancelling the serving Future directly can interrupt cleanup.
See L<PAGI::Response::Stream/When cleanup starts>.

=cut

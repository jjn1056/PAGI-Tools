package PAGI::Middleware::BodyLimit;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Future::AsyncAwait;
use PAGI::Exception::RequestBody ();
use PAGI::Headers ();

sub max_bytes { return $_[0]{max_bytes} }

sub BUILD {
    my ($self, $args) = @_;
    my $limit = $args->{max_bytes};
    Carp::croak('max_bytes must be a nonnegative integer')
        unless defined $limit && $limit =~ /\A[0-9]+\z/;
    $limit =~ s/\A0+(?=[0-9])//;
    $self->{max_bytes} = $limit;
}

sub _too_large {
    my ($limit) = @_;
    return PAGI::Exception::RequestBody->new(
        status_code => 413, reason => 'too_large',
        client_message => "Request body exceeds $limit bytes.",
    );
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    return await $self->app->($scope, $receive, $send) unless $scope->{type} eq 'http';

    my $limit = $self->max_bytes;
    my $length = PAGI::Headers->new($scope->{headers})->get_single('content-length');
    if (defined $length && $length =~ /\A[ \t]*([0-9]+)[ \t]*\z/) {
        my $decimal = $1;
        $decimal =~ s/\A0+(?=[0-9])//;
        # The declaration can have more digits than a native integer.
        die _too_large($limit) if length($decimal) > length($limit)
            || (length($decimal) == length($limit) && $decimal gt $limit);
    }

    my $seen = 0;
    my $overflow;
    my $limited_receive = async sub {
        die $overflow if $overflow;
        my $event = await $receive->();
        if (defined $event && $event->{type} eq 'http.request') {
            $seen += length($event->{body} // '');
            if ($seen > $limit) {
                $overflow = _too_large($limit);
                die $overflow;
            }
        }
        return $event;
    };
    await $self->app->($scope, $limited_receive, $send);
}

1;

__END__

=head1 NAME

PAGI::Middleware::BodyLimit - Limit the bytes an HTTP application receives

=head1 SYNOPSIS

    use PAGI::Middleware::BodyLimit;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Utils qw(with_middleware);

    my $app = with_middleware(
        $upload_app,
        PAGI::Middleware::ErrorHandler->new,
        PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
    );

=head1 DESCRIPTION

Wrap one route to give it an upload limit, or wrap the whole application.
Set C<max_bytes> at construction to a nonnegative integer. The accessor
returns the configured limit. Exactly that many bytes
are allowed. Zero accepts an empty body. Other scope types pass through.

Try F<examples/middleware/body-limit.pl> to count the bytes in a POST.
The example accepts up to 65,536 bytes. ErrorHandler answers a larger
body with a plain-text 413.

If a valid Content-Length declares more than the limit, the middleware
throws before calling the application or pulling a body event. Otherwise
it counts the body bytes of each C<http.request> event the app reads,
including the final event. This works with a bare C<$receive>, a
L<PAGI::Request> reader, and multipart uploads including their framing.

Both paths raise L<PAGI::Exception::RequestBody> with status 413 and
reason C<too_large>. In the second path, the read that crosses the limit
fails. Further reads report the same error. The middleware reads only
when the application asks and leaves any remaining input to the server.

For example, with a 10 MiB limit a route might process 9 MiB and then
ask for the next event. If that event contains 2 MiB, the server has
received it. The route sees the exception and has only the original
9 MiB to clean up. Even with early header rejection, a client may have
already sent bytes while the server was reading the headers.

=head1 COOKBOOK

=head2 Catch a failed read in the route

This digest route wants a 413 that tells the caller how many bytes the
route processed. Wrap it with the middleware in the synopsis. If a read
fails, the digest is discarded as the route returns. A route staging a
file or a database import can remove or roll back partial work here.

    use v5.40;
    use Future::AsyncAwait;
    use Digest::SHA ();
    use PAGI::Request;
    use PAGI::Response::JSON;

    my $upload_app = async sub ($scope, $receive, $send) {
        my $req = PAGI::Request->new(scope => $scope, receive => $receive);
        my $stream = $req->body_stream;
        my $digest = Digest::SHA->new(256);
        my $processed = 0;
        try {
            while (defined(my $bytes = await $stream->next_chunk)) {
                $digest->add($bytes);
                $processed += length $bytes;
            }
        } catch ($error) {
            die $error unless $error isa PAGI::Exception::RequestBody
                && $error->reason eq 'too_large';
            await PAGI::Response::JSON->new(
                status => 413, content => {processed_bytes => $processed},
            )->call($scope, $receive, $send);
            return;
        }
        await PAGI::Response::JSON->new(content => {sha256 => $digest->hexdigest})
            ->call($scope, $receive, $send);
    };

A bare PAGI app can catch the same exception around C<< await $receive->() >>.
An oversized Content-Length bypasses this route entirely.

=head2 Give both rejection paths the same JSON response

List L<PAGI::Middleware::ErrorHandler> before BodyLimit in
L<PAGI::Utils/with_middleware> so it can answer both an oversized
Content-Length and a failed read. If the route has
partial work to discard, let it clean up and rethrow the error first.

Check the reason in the C<renderer> callback. Too many form fields or
multipart parts also give a 413. A bare C<return> leaves those errors
to the default handler.

    use v5.40;
    use PAGI::Middleware::BodyLimit;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Response::JSON;
    use PAGI::Utils qw(with_middleware);

    my $renderer = sub ($error, $scope) {
        return unless $error isa PAGI::Exception::RequestBody
            && $error->reason eq 'too_large';

        return PAGI::Response::JSON->new(
            status  => 413,
            content => { error => 'upload_too_large' },
        );
    };

    my $app = with_middleware(
        $upload_app,
        PAGI::Middleware::ErrorHandler->new(renderer => $renderer),
        PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
    );

Finish reading before starting a success response. Once the response has
started, ErrorHandler rethrows the failure and the server handles the
interrupted response. The server can also enforce its own body limit
before dispatch, outside the application's error handler.

Run F<examples/request/limited-upload.pl> to see this with a file upload.
Its curl commands exercise a saved file, an oversized Content-Length and
a chunked upload. Only the successful upload leaves a file behind.

=cut

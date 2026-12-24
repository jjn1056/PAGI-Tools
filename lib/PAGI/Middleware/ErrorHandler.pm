package PAGI::Middleware::ErrorHandler;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Class::Tiny qw(renderer);
use Future::AsyncAwait;
use Scalar::Util ();
use PAGI::Exception::HTTP;
use PAGI::Response::Text;

# The app, with what it throws answered by response_for: before the
# response starts, and on every scope but lifespan, which passes through.
# What isn't answered, an answer from 500 up, and anything thrown after the
# response started go on to the server unchanged, so it reports them.
async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $app = $self->app;
    if ($scope->{type} eq 'lifespan') {
        await $app->($scope, $receive, $send);
        return;
    }
    my $done = eval { await $app->($scope, $receive, $send); 1 };
    return if $done;
    my $error = $@;
    my $connection = $scope->{'pagi.connection'};
    die $error if $connection->response_started || defined $connection->disconnect_reason
        || _disconnected($error);

    # The answer's status is read before it's sent, inside the eval, so an
    # answer that isn't a Response fails as C6 says, before sending anything.
    my ($response, $server_error);
    my $answered = eval {
        $response = $self->response_for($error, $scope);
        if ($response) {
            $server_error = $response->status >= 500;
            await $response->call($scope, $receive, $send);
        }
        1;
    };
    unless ($answered) {
        my $failure = $@;
        # A lost reply must not hide an independent server error.
        die $server_error ? $error : $failure if _disconnected($failure);
        die _answer_failed($failure, $error);
    }
    die $error unless $response;
    die $error if $server_error;
    return;
}

sub _disconnected {
    my ($error) = @_;
    return Scalar::Util::blessed($error) && $error->isa('Future::Exception')
        && ($error->category // '') eq 'pagi.disconnected';
}

# Give the renderer first choice, then answer HTTP errors in plain text.
sub response_for {
    my ($self, $error, $scope) = @_;
    if (my $renderer = $self->renderer) {
        my $response = $renderer->($error, $scope);
        return $response if defined $response;
    }
    return unless Scalar::Util::blessed($error) && $error->isa('PAGI::Exception::HTTP');
    my $status = $error->status_code;
    return PAGI::Response::Text->new(
        status  => $status,
        content => $error->client_message // PAGI::Exception::HTTP::_reason_phrase($status),
        headers => $error->headers,
    );
}

# Perl has no exception chaining, so one error carries both: the answer's
# failure, then the error it was answering.
sub _answer_failed {
    my ($failure, $error) = @_;
    s/\n\z// for my ($was, $now) = ("$error", "$failure");
    return "the error handler's answer failed: $now (while answering: $was)\n";
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::ErrorHandler - Answers the HTTP errors an application throws

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Exception::HTTP;

    my $app = async sub ($scope, $receive, $send) {
        PAGI::Exception::HTTP->throw(status_code => 404, client_message => 'No such note.')
            unless note_exists($scope->{path});
        ...
    };

    PAGI::Middleware::ErrorHandler->new->wrap($app);

=head1 INHERITANCE

    PAGI::Middleware::ErrorHandler
      PAGI::Middleware
        PAGI::App
          Class::Tiny::Object

=head1 DESCRIPTION

A L<PAGI::Middleware> that answers HTTP exceptions and errors your
C<renderer> recognizes. An unanswered exception goes to the caller.
If it reaches the server before the response starts, the server makes
the 500 and reports the error.

Use L<PAGI::Middleware::ServerError> when that 500 should also go
through outer middleware such as CORS or RequestId. Use ErrorHandler
on a mounted app when the surrounding site should answer unexpected
errors.

A C<pagi.disconnected> failure passes through unchanged. Once the
connection ends, even an independent failure goes straight to the
caller. There is no reply left to send. A transaction owner can still
roll back an interrupted import. Put ErrorHandler outside that transaction
so a handled error such as a 413 cannot make a partial import look successful.

For other failures on a live connection, ErrorHandler asks
L</response_for> for an answer, and:

=over 4

=item * sends the answer, and the error ends there, when its status is
below 500;

=item * sends the answer, then rethrows the error to the server, from 500
up, so the server's log has it, cause and all;

=item * rethrows the error to the server when there's no answer: a plain
C<die>, or an exception nobody answers;

=item * rethrows the error to the server, without asking, once the
response has started (a stream under way, a WebSocket accepted, an SSE
stream started): there's nothing left to answer with.

=back

A rethrown error is the one thrown, unchanged: the same object, or the same
string.

On a C<websocket> or C<sse> scope, an error before the accept or the start
is answered with an HTTP response, which is how PAGI refuses a handshake. A
C<lifespan> scope passes straight through.

By default only L<PAGI::Exception::HTTP> is answered: as plain text, with
its status, its headers, and its C<client_message>, or else the status's
reason phrase (C<Not Found>). The message is sent from 500 up too: it's
meant for the client, and what isn't goes in the error's C<cause>.

Pass a L</renderer> to C<new> to customize an answer inline. A subclass
can also override L</response_for>.

=head1 METHODS

=head2 renderer

    my $renderer = $self->renderer;

The optional callback supplied to C<new>. The base L</response_for> calls
it once in scalar context with the original exception (an object or a
string) and the scope that reached this middleware.

Return a L<PAGI::Response> or leave the choice to the default handler
with a bare C<return> or C<undef>. The callback runs synchronously.
ErrorHandler sends the response and awaits the send. Include the status
and any required headers in your response, such as C<Allow> for a 405.
See L</Give one error a JSON response>.

=head2 response_for

    my $response = $self->response_for($error, $scope);

Return a L<PAGI::Response> to answer C<$error>. Returning nothing from
this method lets the error go on to the server. A subclass can answer its
own exceptions and call C<SUPER::response_for> for the rest. Only that
call reaches the configured L</renderer> and the default HTTP answer.

    package MyApp::Errors {
        use v5.40;
        use parent 'PAGI::Middleware::ErrorHandler';
        use Scalar::Util qw(blessed);
        use PAGI::Response::JSON;

        sub response_for ($self, $error, $scope) {
            return PAGI::Response::JSON->new(status => 410, content => { error => 'deleted' })
                if blessed $error && $error->isa('MyApp::Gone');
            return $self->SUPER::response_for($error, $scope);
        }
    }

    MyApp::Errors->new->wrap($app);

An answer from 500 up is still rethrown after it's sent, so a page you send
for a plain C<die> doesn't keep the error from the server.

=head2 Other HTTP exception classes

Only L<PAGI::Exception::HTTP> is answered by default. An exception class
written for Plack, such as L<HTTP::Exception>, is an error nobody answers
until your C<response_for> says how:

    return PAGI::Response::Text->new(status => $error->code, content => $error->status_message)
        if blessed $error && $error->isa('HTTP::Exception::Base');

L<HTTP::Throwable> is the same, with its own method names.

=head1 WHEN THE ANSWER FAILS

If C<response_for>, or sending its answer, dies, the error it was answering
would be lost: Perl has no exception chaining. So ErrorHandler throws one
error naming both, for the server to report:

    the error handler's answer failed: <the failure> (while answering: <the error>)

=head1 WHERE TO WRAP IT

With L<PAGI::Utils/with_middleware>, list ErrorHandler before the layers
whose errors it should answer.

    use PAGI::Middleware::RequestId;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Middleware::BodyLimit;
    use PAGI::Utils qw(with_middleware);

    my $app = with_middleware(
        $upload,
        PAGI::Middleware::RequestId->new,
        PAGI::Middleware::ErrorHandler->new,
        PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
    );

If Content-Length is too large, BodyLimit throws before the upload runs.
ErrorHandler sends a 413 back through RequestId, so even this reply gets
an C<X-Request-ID> header. Putting RequestId inside ErrorHandler would
leave it out of that reply. The same order works when a read fails partway
through an upload. See L<PAGI::Middleware::BodyLimit/Give both rejection paths the same JSON response>.

=head1 COOKBOOK

=head2 Give one error a JSON response

An API can give a deleted note a JSON response and keep the usual
plain-text answers for other HTTP errors. Here C<$app> throws
C<MyApp::Gone> when the note has been deleted.

    use v5.40;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Response::JSON;

    my $api = PAGI::Middleware::ErrorHandler->new(
        renderer => sub ($error, $scope) {
            return unless $error isa MyApp::Gone;
            return PAGI::Response::JSON->new(
                status => 410, content => {error => 'deleted'},
            );
        },
    )->wrap($app);

Here a bare C<return> lets the base method handle the error. It keeps
the status and headers of an HTTP exception and passes any other error
on to the server. See F<examples/exceptions/notes.pl> for the subclass
version.

=head2 Observe a disconnect without handling it

A middleware can pass the downstream application's Future to this
observer. C<$record> is a synchronous counter. Returning a failed
Future keeps every detail available to the transaction owner outside
the observer.

    use v5.40;
    use Future::AsyncAwait;

    async sub observe_request ($work, $record) {
        return await $work->catch(
            'pagi.disconnected' => sub ($message, $category, $reason, @details) {
                $record->($reason);
                return Future->fail($message, $category, $reason, @details);
            },
        );
    }

For a passive listener that also sees a departure while no operation
is pending, register C<on_disconnect> on the connection.

=head1 SEE ALSO

L<PAGI::Exception::HTTP>, L<PAGI::Middleware>, L<PAGI::Middleware::ServerError>

=cut

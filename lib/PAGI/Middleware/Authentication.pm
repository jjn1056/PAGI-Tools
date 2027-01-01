package PAGI::Middleware::Authentication;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny qw(backend);
use Future ();
use Future::AsyncAwait;
use Scalar::Util ();
use PAGI::Auth ();
use PAGI::HTTPConnection ();

sub BUILD {
    my ($self) = @_;
    Carp::croak('Authentication requires a backend code reference')
        unless ref($self->backend) eq 'CODE';
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $type = $scope->{type} // '';
    return await $self->app->($scope, $receive, $send)
        unless $type eq 'http' || $type eq 'websocket' || $type eq 'sse';

    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my @result = await Future->wrap(scalar $self->backend->($conn));
    Carp::croak('Authentication backend must return one PAGI::Auth result')
        unless @result == 1 && Scalar::Util::blessed($result[0]) && $result[0]->isa('PAGI::Auth');

    await $self->app->({ %$scope, 'pagi.auth' => $result[0] }, $receive, $send);
}

1;

__END__

=head1 NAME

PAGI::Middleware::Authentication - Identify the caller before dispatch

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Auth;
    use PAGI::Middleware::Authentication;

    sub application ($app, $store) {
        my $auth = PAGI::Middleware::Authentication->new(
            backend => async sub ($conn) {
                my $field = $conn->headers->authorization('Bearer');
                return PAGI::Auth->anonymous(failure => 'invalid_request')
                    if $field->is_malformed;
                return PAGI::Auth->anonymous unless $field->has_credentials;
                my $row = await $store->find($field->token);
                return PAGI::Auth->anonymous(failure => 'invalid_token')
                    unless defined $row;
                return PAGI::Auth->authenticated(
                    user => $row->{user}, scopes => $row->{scopes},
                );
            },
        );
        return $auth->wrap($app);
    }

=head1 DESCRIPTION

The required C<backend> coderef receives one L<PAGI::HTTPConnection>. It can
inspect headers, cookies and the incoming scope. The wrapped application
owns the body. A session backend needs its session layer outside this one.
To adapt an object use C<< backend => sub ($conn) { $object->authenticate($conn) } >>.

Return one L<PAGI::Auth> result, directly or through a Future. Both anonymous
and authenticated callers reach the application. Its handlers retrieve the
result with C<< PAGI::Auth->from($request) >> and decide when to challenge
the caller. Exceptions and failed Futures propagate to the outer stack.
Wrap Authentication in L<PAGI::Middleware::ErrorHandler> to handle HTTP
exceptions raised by either the backend or the application.

Each layer sets C<pagi.auth> on a shallow copy of the scope. A nested
layer can replace the result for its own application. Lifespan and other
unrecognized scope types pass through unchanged.

The backend runs once for an HTTP request or at the start of an SSE or
WebSocket connection. A handler can decline or deny before starting or
accepting. Checking a first WebSocket message or refreshing credentials
during a stream belongs to the application.

See F<examples/auth-notes/app.pl> for public and protected handlers using
the same backend.

=cut

package PAGI::Middleware::Authentication;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Future ();
use Future::AsyncAwait;
use Scalar::Util ();
use PAGI::Auth ();
use PAGI::HTTPConnection ();

sub backend {
    my ($self, $backend) = @_;
    return $self->{backend} if @_ == 1;
    Carp::croak('Authentication requires a backend object with an authenticate method'
        . ' (wrap callbacks with PAGI::Auth::Backend->from_code)')
        unless Scalar::Util::blessed($backend) && $backend->can('authenticate');
    return $self->{backend} = $backend;
}

use Class::Tiny qw(backend);

sub BUILD {
    my ($self, $args) = @_;
    $self->backend($args->{backend});
}

sub should_authenticate {
    my ($self, $scope) = @_;
    my $type = $scope->{type} // '';
    return $type eq 'http' || $type eq 'websocket' || $type eq 'sse';
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    return await $self->app->($scope, $receive, $send)
        unless $self->should_authenticate($scope);

    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my @result = await Future->wrap(scalar $self->backend->authenticate($conn));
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
    use PAGI::Middleware::Authentication;

    package MyApp::Backend {
        use Class::Tiny qw(store);
        use Future::AsyncAwait;
        use PAGI::Auth;

        async sub authenticate ($self, $conn) {
            my $token = $conn->headers->bearer_token;
            return PAGI::Auth->anonymous unless defined $token;
            my $user = await $self->store->find_user($token);
            return PAGI::Auth->anonymous(failure => 'invalid_token')
                unless defined $user;
            return PAGI::Auth->authenticated(user => $user);
        }
    }

    sub application ($app, $store) {
        my $backend = MyApp::Backend->new(store => $store);
        return PAGI::Middleware::Authentication->new(backend => $backend)->wrap($app);
    }

=head1 DESCRIPTION

Pass an object with an C<authenticate> method as C<backend>. No inheritance
is required. To use a callback, wrap it explicitly with
L<PAGI::Auth::Backend/from_code> when building the application.

The method receives one L<PAGI::HTTPConnection>. It can inspect headers,
cookies and the incoming scope. The wrapped application owns the body.
A session backend needs its session layer outside this one.

Return one L<PAGI::Auth> result, directly or through a Future. Both anonymous
and authenticated callers reach the application. Its handlers retrieve the
result with C<< PAGI::Auth->from($request) >> and decide when to challenge
the caller. Exceptions and failed Futures propagate to the outer stack.
Wrap Authentication in L<PAGI::Middleware::ErrorHandler> to handle HTTP
exceptions raised by either the backend or the application.

Each layer sets C<pagi.auth> on a shallow copy of the scope. A nested
layer can replace the result for its own application.

The backend runs once for an HTTP request or at the start of an SSE or
WebSocket connection. A handler can decline or deny before starting or
accepting. Checking a first WebSocket message or refreshing credentials
during a stream belongs to the application.

See F<examples/middleware/authentication.pl> for a custom backend and
F<examples/auth-notes/app.pl> for an asynchronous callback adapter.

=head1 SUBCLASSING

=head2 should_authenticate($scope)

Called once per incoming scope, before the middleware builds the connection.
Return true to run the backend. The default selects C<http>, C<websocket>
and C<sse>. All other scopes, including C<lifespan>, pass through unchanged.

To add a scope type, delegate the remaining cases to the parent method.

    package MyApp::Authentication {
        use v5.40;
        use parent 'PAGI::Middleware::Authentication';

        sub should_authenticate ($self, $scope) {
            return 1 if ($scope->{type} // '') eq 'custom';
            return $self->SUPER::should_authenticate($scope);
        }
    }

The backend still receives a L<PAGI::HTTPConnection> built from the scope.
It can read custom fields through C<< $conn->scope >>.

=cut

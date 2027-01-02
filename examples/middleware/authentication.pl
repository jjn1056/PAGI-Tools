#!/usr/bin/env perl
# pagi-server --app examples/middleware/authentication.pl --port 5000
# curl -i http://localhost:5000/
# curl -i -H 'Authorization: Bearer alice-secret-token' http://localhost:5000/profile
# curl -i -H 'Authorization: Bearer bob-admin-token' http://localhost:5000/admin

use v5.40;
use PAGI::Auth;
use PAGI::Headers;
use PAGI::Lifespan;
use PAGI::Middleware::Authentication;
use PAGI::Response::JSON;
use PAGI::Response::Text;

package BearerDemo::AppUser {
    use Class::Tiny qw(user_id username);

    sub display_name ($self) { $self->username }
    sub identity ($self)     { '' . $self->user_id }
}

package BearerDemo::BearerAuthBackend {
    use Class::Tiny qw(tokens);

    sub authenticate ($self, $conn) {
        my $headers = $conn->headers;
        my $fields = $headers->get_all('authorization');
        return PAGI::Auth->anonymous unless @$fields;
        return PAGI::Auth->anonymous if @$fields == 1 && !length $fields->[0];

        my $token = $headers->bearer_token;
        return PAGI::Auth->anonymous(
            failure => 'Invalid Authorization header format. Expected: Bearer <token>',
        ) unless defined $token;

        my $record = $self->tokens->{$token};
        return PAGI::Auth->anonymous(failure => 'Invalid or expired token') unless $record;
        return PAGI::Auth->authenticated(
            user => BearerDemo::AppUser->new(
                user_id  => $record->{user_id},
                username => $record->{username},
            ),
            scopes => $record->{scopes},
        );
    }
}

package BearerDemo;

sub on_auth_error ($detail) {
    return PAGI::Response::JSON->new(
        status  => 401,
        headers => ['www-authenticate' => PAGI::Headers->www_authenticate('Bearer', realm => 'demo')],
        content => {error => 'unauthorized', detail => $detail},
    );
}

sub public_home ($auth) {
    return PAGI::Response::JSON->new(content => {
        message => 'Welcome, guest! Pass a Bearer token to log in.',
    }) unless $auth->is_authenticated;

    return PAGI::Response::JSON->new(content => {
        message => 'Welcome back, ' . $auth->user->display_name . '!',
        scopes  => $auth->scopes,
    });
}

sub profile ($auth) {
    return PAGI::Response::JSON->new(content => {
        user_id  => $auth->user->identity,
        username => $auth->user->display_name,
        scopes   => $auth->scopes,
    });
}

sub admin_panel ($auth) {
    return PAGI::Response::JSON->new(content => {
        status => 'access_granted',
        admin  => $auth->user->display_name,
        secret_system_metrics => {active_nodes => 4, cpu_load => 0.42},
    });
}

# The application decides which grants each handler needs.
sub requires ($handler, @scopes) {
    return sub ($auth) {
        return PAGI::Response::Text->new(status => 403, content => 'Forbidden')
            unless $auth->is_authenticated && $auth->has_all_scopes(@scopes);
        return $handler->($auth);
    };
}

my %routes = (
    '/'        => \&public_home,
    '/profile' => requires(\&profile, 'authenticated'),
    '/admin'   => requires(\&admin_panel, 'authenticated', 'admin'),
);

sub dispatch ($scope) {
    my $auth = PAGI::Auth->from($scope);
    # A bad credential fails even on the public route. Guests can still visit.
    return on_auth_error($auth->failure) if defined $auth->failure;

    my $handler = $routes{$scope->{path}};
    return PAGI::Response::Text->new(status => 404, content => 'Not Found') unless $handler;
    return PAGI::Response::Text->new(
        status => 405, content => 'Method Not Allowed', headers => [allow => 'GET, HEAD'],
    ) unless $scope->{method} eq 'GET' || $scope->{method} eq 'HEAD';
    return $handler->($auth);
}

# Public demo tokens. The backend supplies the 'authenticated' scope explicitly.
my $backend = BearerDemo::BearerAuthBackend->new(tokens => {
    'alice-secret-token' => {user_id => 101, username => 'alice', scopes => ['authenticated']},
    'bob-admin-token'    => {user_id => 102, username => 'bob', scopes => ['authenticated', 'admin']},
});
my $auth = PAGI::Middleware::Authentication->new(backend => $backend);
my $app = $auth->wrap(sub ($scope, $receive, $send) {
    die "Expected an HTTP request\n" unless $scope->{type} eq 'http';
    return dispatch($scope)->call($scope, $receive, $send);
});

PAGI::Lifespan->wrap($app);

#!/usr/bin/env perl
# pagi-server -Ilib --host 127.0.0.1 --workers 1 --app examples/auth-jwt-sandbox/app.pl
use v5.40;

use Crypt::URandom ();
use PAGI::App::URLMap;
use PAGI::Auth;
use PAGI::Headers;
use PAGI::Lifespan;
use PAGI::Middleware::Authentication;
use PAGI::Response::File;
use PAGI::Response::JSON;
use PAGI::Response::Text;

package JWTSandbox::Tokens {
    use Class::Tiny qw(key);
    use Crypt::JWT 0.038 qw(encode_jwt decode_jwt);

    # Dummy login. Anyone running the walkthrough can be Alice.
    sub issue ($self) {
        return encode_jwt(
            key => $self->key, alg => 'HS256',
            payload => {sub => 'alice_dev', role => 'developer', exp => time + 3600},
        );
    }

    sub authenticate ($self, $conn) {
        my $field = $conn->headers->authorization('Bearer');
        return PAGI::Auth->anonymous(failure => 'invalid_request') if $field->is_malformed;
        return PAGI::Auth->anonymous unless $field->has_credentials;

        my $claims;
        try {
            $claims = decode_jwt(
                token => $field->token, key => $self->key,
                accepted_alg => 'HS256', verify_exp => 1,
            );
        } catch ($error) {
            return PAGI::Auth->anonymous(failure => 'invalid_token');
        }

        return PAGI::Auth->anonymous(failure => 'invalid_token')
            unless ref($claims) eq 'HASH' && defined $claims->{sub}
                && !ref($claims->{sub}) && length($claims->{sub}) && !ref($claims->{role});

        # Only the application assigns grants. A role is just a verified claim.
        return PAGI::Auth->authenticated(
            user        => $claims->{sub},
            credentials => $claims,
            scopes      => ['authenticated'],
        );
    }
}

package JWTSandbox::RequireLogin {
    use parent 'PAGI::Middleware';

    sub call ($self, $scope, $receive, $send) {
        my $auth = PAGI::Auth->from($scope);
        return $self->app->($scope, $receive, $send) if $auth->is_authenticated;

        my $failure = $auth->failure;
        my $malformed = ($failure // '') eq 'invalid_request';
        my @params = (realm => 'jwt-sandbox');
        push @params, error => ($malformed ? 'invalid_request' : 'invalid_token') if defined $failure;
        my $response = PAGI::Response::JSON->new(
            status => $malformed ? 400 : 401,
            headers => ['www-authenticate' => PAGI::Headers->www_authenticate('Bearer', @params)],
            content => {error => $malformed ? 'Malformed Authorization header.'
                                            : 'Please sign in to access the vault.'},
        );
        return $response->call($scope, $receive, $send);
    }
}

package JWTSandbox::Vault {
    use parent 'PAGI::App::Endpoint::HTTP';

    # URLMap removes /protected. Both paths have already passed RequireLogin.
    sub get ($self, $req) {
        return PAGI::Response::JSON->new(content => {items => ['Notebook', 'Pencil']})
            if $req->path eq '/catalog';
        return PAGI::Response::Text->new(status => 404, content => 'Not Found')
            unless $req->path eq '/';

        my $auth = PAGI::Auth->from($req);
        return PAGI::Response::JSON->new(content => {
            message            => 'Success! You accessed the vault.',
            user_authenticated => $auth->is_authenticated ? \1 : \0,
            username           => $auth->user,
            role               => $auth->credentials->{role},
            assigned_scopes    => $auth->scopes,
        });
    }
}

package JWTSandbox;
use PAGI::Utils qw(app_home with_middleware);

my $page = PAGI::Response::File->new(
    path => app_home(__FILE__, 'public', 'index.html'),
    content_type => 'text/html; charset=utf-8',
);

sub public_response ($scope, $tokens) {
    my ($path, $method) = @$scope{qw(path method)};
    return $page if $path eq '/' && ($method eq 'GET' || $method eq 'HEAD');
    if ($path eq '/login' && $method eq 'POST') {
        return PAGI::Response::JSON->new(
            content => {token => $tokens->issue}, headers => ['cache-control' => 'no-store'],
        );
    }
    return PAGI::Response::Text->new(status => 404, content => 'Not Found')
        unless $path eq '/' || $path eq '/login';
    return PAGI::Response::Text->new(
        status => 405, content => 'Method Not Allowed',
        headers => [allow => $path eq '/' ? 'GET, HEAD' : 'POST'],
    );
}

sub build_app ($key) {
    my $tokens = JWTSandbox::Tokens->new(key => $key);
    my $map = PAGI::App::URLMap->new(default => sub ($scope, $receive, $send) {
        return public_response($scope, $tokens)->call($scope, $receive, $send);
    });
    $map->mount('/protected' => with_middleware(
        JWTSandbox::Vault->new,
        PAGI::Middleware::Authentication->new(backend => $tokens),
        JWTSandbox::RequireLogin->new,
    ));
    my $app = $map->to_app;
    return PAGI::Lifespan->wrap(sub ($scope, $receive, $send) {
        die "Expected HTTP\n" unless $scope->{type} eq 'http';
        return $app->($scope, $receive, $send);
    });
}

JWTSandbox::build_app(Crypt::URandom::urandom(32));

use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
plan skip_all => 'optional JWT sandbox requires Crypt::JWT 0.038'
    unless eval { require Crypt::JWT; Crypt::JWT->VERSION('0.038'); 1 };

local $ENV{PAGI_HOME};
my $app = do './examples/auth-jwt-sandbox/app.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app, raise_app_exceptions => 1);

sub bearer { return {Authorization => "Bearer $_[0]"} }

subtest 'the public endpoints stay outside authentication' => sub {
    my $headers = {Authorization => 'Bearer first second'};
    my $page = $client->get('/', headers => $headers);
    is $page->status, 200;
    like $page->text, qr/<h1>JWT Learning Sandbox<\/h1>/;
    like $page->text, qr{/protected/catalog}, 'the walkthrough exercises the second route';
    my $login = $client->post('/login', headers => $headers);
    is $login->status, 200;
    is $login->header('Cache-Control'), 'no-store';
    ok length $login->json->{token};
    is $client->get('/login')->status, 405;
    is $client->post('/login/extra')->status, 404;
    is $client->get('/protected/missing')->status, 401, 'the guard runs before child dispatch';
    is $client->get('/protected-extra')->status, 404;
};

subtest 'one login opens both protected routes' => sub {
    my $issued = $client->post('/login')->json->{token};
    my $headers = bearer($issued);
    my $vault = $client->get('/protected', headers => $headers);
    is $vault->status, 200;
    is $vault->header('WWW-Authenticate'), undef;
    is $vault->json, {
        message => 'Success! You accessed the vault.',
        user_authenticated => T(),
        username => 'alice_dev',
        role => 'developer',
        assigned_scopes => ['authenticated'],
    };
    my $catalog = $client->get('/protected/catalog', headers => $headers);
    is [$catalog->status, $catalog->json], [200, {items => ['Notebook', 'Pencil']}];
    is $client->get('/protected/missing', headers => $headers)->status, 404;
    is $client->get('/protected/catalog/extra', headers => $headers)->status, 404;
    is $client->post('/protected', headers => $headers)->status, 405;
    is $client->get('/protected')->status, 401, 'the next request is a guest';
};

# A separate app with a known fixture key lets us exercise real signed claims.
my $key = 'jwt-sandbox-test-signing-key-for-fixtures-only';
my $fixture = PAGI::Test::Client->new(
    app => JWTSandbox::build_app($key), raise_app_exceptions => 1,
);

sub signed_token {
    my ($claims, $signing_key, $alg) = @_;
    return Crypt::JWT::encode_jwt(
        key => $signing_key // $key, alg => $alg // 'HS256', payload => $claims,
    );
}

subtest 'login issues a one-hour token' => sub {
    my $start = time;
    my $issued = $fixture->post('/login')->json->{token};
    my $claims = Crypt::JWT::decode_jwt(
        token => $issued, key => $key, accepted_alg => 'HS256', verify_exp => 1,
    );
    ok $claims->{exp} >= $start + 3600 && $claims->{exp} <= time + 3600;
};

subtest 'verified claims are available without becoming grants' => sub {
    my $claims = {
        sub => 'pat', exp => time + 300, role => 'administrator',
        scopes => ['admin'], private_note => 'never display this',
    };
    my $token = signed_token($claims);
    my $response = $fixture->get('/protected', headers => bearer($token));
    is $response->status, 200;
    is $response->json, {
        message => 'Success! You accessed the vault.',
        user_authenticated => T(),
        username => 'pat', role => 'administrator',
        assigned_scopes => ['authenticated'],
    };
    my $zero = signed_token({sub => '0', exp => time + 300});
    my $user = $fixture->get('/protected', headers => bearer($zero));
    is [$user->status, $user->json->{username}], [200, '0'], 'a false user ID is still a user';
    is $client->get('/protected', headers => bearer($token))->status, 401,
        'another instance has a different signing key';
};

subtest 'both routes use the same refusal policy' => sub {
    my $valid = {sub => 'pat', exp => time + 300};
    my $token = signed_token($valid);
    for my $case (
        ['missing', {}, 401],
        ['other scheme', {Authorization => 'Basic abc'}, 401],
        ['malformed', bearer('first second'), 400, 'invalid_request'],
        ['duplicate', [['Authorization', "Bearer $token"], ['Authorization', "Bearer $token"]],
            400, 'invalid_request'],
        ['invalid', bearer('absolute-gibberish-token'), 401, 'invalid_token'],
        ['expired', bearer(signed_token({%$valid, exp => time - 60})), 401, 'invalid_token'],
        ['missing expiry', bearer(signed_token({sub => 'pat'})), 401, 'invalid_token'],
        ['missing subject', bearer(signed_token({exp => time + 300})), 401, 'invalid_token'],
        ['empty subject', bearer(signed_token({%$valid, sub => ''})), 401, 'invalid_token'],
        ['invalid subject', bearer(signed_token({%$valid, sub => []})), 401, 'invalid_token'],
        ['invalid role', bearer(signed_token({%$valid, role => {}})), 401, 'invalid_token'],
        ['other key', bearer(signed_token($valid, 'another-fixture-key-long-enough-for-hs256')),
            401, 'invalid_token'],
        ['other algorithm', bearer(signed_token($valid, $key, 'HS384')), 401, 'invalid_token'],
    ) {
        my ($name, $headers, $status, $error) = @$case;
        my $challenge = 'Bearer realm="jwt-sandbox"';
        $challenge .= qq{, error="$error"} if defined $error;
        my $message = $status == 400 ? 'Malformed Authorization header.'
                                     : 'Please sign in to access the vault.';
        for my $path ('/protected', '/protected/catalog') {
            my $res = $fixture->get($path, headers => $headers);
            is [$res->status, $res->header('WWW-Authenticate'), $res->json],
                [$status, $challenge, {error => $message}], "$path, $name";
        }
    }
};

done_testing;

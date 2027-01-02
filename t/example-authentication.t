use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;

my $app = do './examples/middleware/authentication.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app, raise_app_exceptions => 1);
my $alice = {Authorization => 'Bearer alice-secret-token'};
my $bob   = {Authorization => 'Bearer bob-admin-token'};

my $home = $client->get('/');
is [$home->status, $home->json],
    [200, {message => 'Welcome, guest! Pass a Bearer token to log in.'}], 'public home';

my $profile = $client->get('/profile');
is [$profile->status, $profile->text], [403, 'Forbidden'], 'guest lacks the authenticated scope';

my $challenge = 'Bearer realm="demo"';
my $bad = $client->get('/', headers => {Authorization => 'Bearer wrong'});
is [$bad->status, $bad->json],
    [401, {error => 'unauthorized', detail => 'Invalid or expired token'}],
    'even the public home rejects an invalid token';
is $bad->header('WWW-Authenticate'), $challenge, 'challenge a rejected token';

my $me = $client->get('/profile', headers => $alice);
is [$me->status, $me->json],
    [200, {user_id => '101', username => 'alice', scopes => ['authenticated']}], 'Alice sees her profile';
like $me->content, qr/"user_id"\s*:\s*"101"/, 'the identity is a JSON string';

is $client->get('/admin', headers => $alice)->status, 403, 'Alice lacks the admin scope';
my $admin = $client->get('/admin', headers => $bob);
is [$admin->status, $admin->json], [200, {
    status => 'access_granted', admin => 'bob',
    secret_system_metrics => {active_nodes => 4, cpu_load => 0.42},
}], 'Bob has both scopes';

is $client->get('/', headers => $alice)->json,
    {message => 'Welcome back, alice!', scopes => ['authenticated']};
is $client->get('/profile', headers => {Authorization => 'bEaReR bob-admin-token'})->json,
    {user_id => '102', username => 'bob', scopes => ['authenticated', 'admin']};
is $client->get('/admin')->status, 403, 'guest remains a guest after Bob';
is $client->get('/', headers => {Authorization => ''})->json, $home->json;
is $client->get('/profile', headers => {Authorization => 'Bearer wrong'})->status, 401;
for my $headers (
    {Authorization => 'Basic dTpw'},
    {Authorization => 'Bearer'},
    {Authorization => "Bearer\tbob-admin-token"},
    [['Authorization', 'Bearer bob-admin-token'], ['Authorization', 'Bearer alice-secret-token']],
) {
    my $response = $client->get('/admin', headers => $headers);
    is $response->header('WWW-Authenticate'), $challenge, 'challenge malformed or non-Bearer input';
    is [$response->status, $response->json], [401, {
        error => 'unauthorized',
        detail => 'Invalid Authorization header format. Expected: Bearer <token>',
    }], 'reject malformed or non-Bearer input before checking permissions';
}

is $client->get('/admin/extra', headers => $bob)->status, 404;
is $client->post('/profile', headers => $alice)->status, 405;
is $client->head('/profile', headers => $alice)->status, 200;

done_testing;

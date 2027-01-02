use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/auth-cookie-login/app.pl' or die $@ || $!;

sub browser { PAGI::Test::Client->new(app => $app, raise_app_exceptions => 1) }

sub form_token {
    my ($page) = @_;
    my ($token) = $page->text =~ /name="csrf_token" value="([^"]+)"/;
    return $token;
}

sub redirect_to {
    my ($response, $location, $why) = @_;
    is [$response->status, $response->header('location')], [303, $location], $why;
}

my $alice = browser();
my $bob = browser();
my %login = (username => 'alice', password => 'demo');

subtest 'guests and failed logins' => sub {
    redirect_to $alice->get('/'), '/login', 'profile requires a login';
    redirect_to $alice->get('/admin'), '/login', 'admin also requires a login';
    is $alice->cookie('demo_login'), undef, 'the redirect alone needs no session';

    my $page = $alice->get('/login');
    is $page->status, 200;
    like $page->text, qr{<form method="post" action="/login">};
    my $token = form_token($page);
    ok length $token, 'the login form belongs to this browser';
    is $alice->post('/login', form => \%login)->status, 403, 'missing form token';
    is $bob->post('/login', form => {%login, csrf_token => $token})->status, 403,
        'a different browser needs its own form';

    my $failed = $alice->post('/login', form => {%login, csrf_token => $token, password => 'wrong'});
    like $failed->text, qr/Invalid username or password/;
    redirect_to $alice->get('/'), '/login', 'wrong password leaves Alice signed out';
    my $unknown = $alice->post('/login', form => {%login, username => 'unknown', csrf_token => $token});
    like $unknown->text, qr/Invalid username or password/, 'the demo password needs a known account';
    is $alice->post('/login', body => 'untyped')->status, 415, 'form errors reach ErrorHandler';
};

subtest 'a redirected request sees the new identity and current grants' => sub {
    for my $case ([$alice, 'alice', 'Alice'], [$bob, 'bob', 'Bob']) {
        my ($client, $id, $name) = @$case;
        my $token = form_token($client->get('/login'));
        my $before = $client->cookie('demo_login');
        ok length $before;
        my $response = $client->post('/login', form => {
            username => $id, password => 'demo', csrf_token => $token,
        });
        redirect_to $response, '/', "$name returns to the profile";
        isnt $client->cookie('demo_login'), $before, 'login rotates the session ID';
        my $profile = $client->get('/');
        is $profile->status, 200;
        like $profile->text, qr/\b$name\b/, 'profile uses the session identity';
        like $profile->text, qr{<form method="post" action="/logout">};
        isnt form_token($profile), $token, 'new form token after login';
        is $client->post('/logout', form => {csrf_token => $token})->status, 403,
            'the previous login form cannot log the user out';
    }
    is $alice->get('/admin')->status, 403, 'signed in without admin';
    my $report = $bob->get('/admin');
    is $report->status, 200, 'admin grant opens the report';
    like $report->text, qr/Active projects/;
};

subtest 'logout is a POST and ends just one session' => sub {
    is $bob->get('/logout')->status, 405;
    is $bob->post('/logout', form => {})->status, 403;
    my $token = form_token($bob->get('/'));
    ok length $token, 'still signed in';
    my $out = $bob->post('/logout', form => {csrf_token => $token});
    redirect_to $out, '/login', 'redirect after clearing the session';
    like $out->header('set-cookie'), qr/Max-Age=0/i;
    redirect_to $bob->get('/admin'), '/login', 'Bob is a guest again';
    is $alice->get('/')->status, 200, 'Alice stays signed in';
    is $alice->get('/admin/extra')->status, 404, 'only exact paths match';
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use File::Temp qw(tempdir);
use Future ();
use PAGI::Middleware::Maintenance;
use PAGI::Response::HTML;
use PAGI::Response::Text;
use PAGI::Test::Client;

my $shop = PAGI::Response::Text->new(content => 'Open');

sub client {
    my $app = PAGI::Middleware::Maintenance->new(@_)->wrap($shop);
    return PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
}

subtest 'only enabled HTTP requests get the maintenance response' => sub {
    is client()->get('/')->content, 'Open', 'off by default';
    my $http = client(enabled => 1);
    my $res = $http->get('/');
    is $res->status, 503;
    is $res->content_type, 'text/plain; charset=utf-8';
    is $res->content, 'Service Unavailable';
    is $res->header('retry-after'), undef;
    is $http->post('/checkout')->status, 503;
    is $http->head('/')->content, '';

    my $app = PAGI::Middleware::Maintenance->new(
        enabled => sub { die 'only check HTTP requests' },
    )->wrap(sub { Future->done($_[0]{type}) });
    for my $type (qw(websocket sse lifespan)) {
        is $app->({type => $type}, undef, undef)->get, $type;
    }
};

subtest 'bypasses match the current path or the client in the scope' => sub {
    my $app = PAGI::Middleware::Maintenance->new(
        enabled => 1,
        bypass_paths => ['/health', qr{\A/status/}],
        bypass_ips => ['::1', '192.0.2.128/25'],
        response => sub { Future->done(503) },
    )->wrap(sub { Future->done(200) });
    for my $case (
        ['/health', undef, 200], ['/healthz', undef, 503],
        ['/status/db', undef, 200], ['/orders', '::1', 200],
        ['/orders', '192.0.2.128', 200], ['/orders', '192.0.2.127', 503],
        ['/orders', '2001:db8::1', 503], ['/orders', undef, 503],
    ) {
        my ($path, $ip, $expected) = @$case;
        my $scope = { type => 'http', path => $path, headers => [['x-forwarded-for', '::1']] };
        $scope->{client} = [$ip, 12345] if defined $ip;
        is $app->($scope, undef, undef)->get, $expected, "$path from " . ($ip // 'unknown');
        ok !exists $scope->{client}, 'no client added' unless defined $ip;
    }
};

subtest 'IPv4 prefix boundaries and invalid ranges' => sub {
    for my $case (
        ['0.0.0.0/0', '192.0.2.7', 200], ['0.0.0.0/0', '::1', 503],
        ['192.0.2.7/32', '192.0.2.7', 200], ['192.0.2.7/32', '192.0.2.8', 503],
        ['192.0.2.7/33', '192.0.2.7', 503], ['999.0.0.0/0', '192.0.2.7', 503],
    ) {
        my ($range, $ip, $expected) = @$case;
        my $app = PAGI::Middleware::Maintenance->new(
            enabled => 1, bypass_ips => [$range], response => sub { Future->done(503) },
        )->wrap(sub { Future->done(200) });
        is $app->({type => 'http', path => '/', client => [$ip, 1]}, undef, undef)->get,
            $expected, "$ip against $range";
    }
};

subtest 'only the maintenance reply gets the configured Retry-After' => sub {
    my $page = PAGI::Response::HTML->new(
        status => 503, content => '<p>Back soon</p>', headers => ['retry-after' => 45],
    );
    my $http = client(enabled => 1, response => $page, retry_after => 0, bypass_paths => ['/live']);
    my $res = $http->get('/');
    is $res->status, 503;
    is $res->content, '<p>Back soon</p>';
    is $res->content_type, 'text/html; charset=utf-8';
    is $res->header_all('retry-after'), ['0'];
    is $http->get('/live')->header('retry-after'), undef;
    is client(enabled => 1, response => $page)->get('/')->header('retry-after'), '45';
};

subtest 'a native response keeps its start event and sees send failures' => sub {
    my $start = {type => 'http.response.start', status => 503,
        headers => [['Retry-After', '5'], ['x-info', 'back soon'], ['retry-after', '10']]};
    my $app = PAGI::Middleware::Maintenance->new(
        enabled => 1, retry_after => 60, response => sub { $_[2]->($start) },
    )->wrap(sub { die 'unexpected application call' });
    my $send = Future->new;
    my $result = $app->({type => 'http', path => '/'}, sub { die 'unexpected read' }, sub {
        is $_[0]{headers}, [['x-info', 'back soon'], ['retry-after', '60']];
        return $send;
    });
    ok !$result->is_ready, 'waits for the send';
    $send->fail('gone', 'pagi.disconnected');
    is [$result->failure], ['gone', 'pagi.disconnected'];
    is $start->{headers}, [['Retry-After', '5'], ['x-info', 'back soon'], ['retry-after', '10']];
};

subtest 'toggle the example without restarting or losing the health check' => sub {
    skip_all 'the example needs Perl 5.40' if $] < 5.040;
    local $ENV{PAGI_HOME} = tempdir(CLEANUP => 1);
    my $app = do './examples/middleware/maintenance.pl' or die $@ || $!;
    my $http = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    is $http->get('/')->status, 200;
    my $flag = "$ENV{PAGI_HOME}/maintenance.flag";
    open my $fh, '>', $flag or die $!;
    close $fh or die $!;
    my $res = $http->get('/');
    is $res->status, 503;
    is $res->header('retry-after'), '60';
    is $http->get('/health')->json->{status}, 'ok';
    unlink $flag or die $!;
    is $http->get('/')->status, 200;
};

done_testing;

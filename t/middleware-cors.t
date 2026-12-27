use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Headers;
use PAGI::Middleware::CORS;
use PAGI::Response;
use PAGI::Test::Client;

my $origin = 'https://app.example.com';
my $other  = 'https://other.example.com';
my $allow  = 'access-control-allow-origin';
my $method = 'access-control-request-method';

subtest 'public access is static, credentials require named origins' => sub {
    my $cors = PAGI::Middleware::CORS->new(app => PAGI::Response->new(content => 'ok'));
    my $client = PAGI::Test::Client->new(app => $cors, lowercase_headers => 1);
    for my $headers ([], [[Origin => $origin]]) {
        my $res = $client->get('/', headers => $headers);
        is $res->header_all($allow), ['*'];
        is $res->header('vary'), undef, 'same answer for every origin';
        is $res->header('access-control-allow-credentials'), undef;
    }
    like dies { PAGI::Middleware::CORS->new(credentials => 1) }, qr/credentials.*origins/;
    like dies { PAGI::Middleware::CORS->new(credentials => 1, origins => [$origin, '*']) },
        qr/credentials.*origins/;
    like dies { PAGI::Middleware::CORS->new(origin => [$origin]) }, qr/unknown option.*origin/,
        'a typo cannot silently leave access public';
};

subtest 'only a preflight bypasses the app' => sub {
    my $calls = 0;
    my $app = PAGI::Middleware::CORS->new(
        origins => [$origin], credentials => 1, methods => [qw(GET PUT)],
        headers => [qw(Content-Type X-Token)], expose_headers => ['X-Total'], max_age => 0,
    )->wrap(sub {
        ++$calls;
        return PAGI::Response->new(content => 'route')->call(@_);
    });
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $res = $client->options('/', headers => [[Origin => $origin], [$method => 'PUT'],
        ['Access-Control-Request-Headers' => 'x-token']]);
    is $res->status, 204;
    is $res->content, '';
    is $res->content_length, undef;
    is $res->content_type, undef;
    is $res->header($allow), $origin;
    is $res->header('access-control-allow-credentials'), 'true';
    is $res->header('access-control-allow-methods'), 'GET, PUT';
    is $res->header('access-control-allow-headers'), 'Content-Type, X-Token';
    is $res->header('access-control-max-age'), '0';
    is $res->header('access-control-expose-headers'), undef;
    is $res->header('vary'), 'Origin';

    my $outside = $client->options('/', headers => [[origin => $origin], [$method => 'DELETE'],
        ['access-control-request-headers' => 'x-private']]);
    is $outside->header('access-control-allow-methods'), 'GET, PUT', 'never echo a requested method';
    is $outside->header('access-control-allow-headers'), 'Content-Type, X-Token';

    my $denied = $client->options('/', headers => [[origin => $other], [$method => 'PUT']]);
    is $denied->status, 204;
    is [grep { $_->[0] =~ /^access-control-/ } @{$denied->header_pairs}], [];
    is $denied->header('vary'), 'Origin';
    is $calls, 0, 'neither preflight ran the app';

    my $ordinary = $client->options('/', headers => [[origin => $origin]]);
    is $ordinary->content, 'route';
    is $ordinary->header($allow), $origin;
    is $ordinary->header('access-control-allow-credentials'), 'true';
    is $ordinary->header('access-control-expose-headers'), 'X-Total';
    is $ordinary->header('access-control-allow-methods'), undef;
    is $client->options('/', headers => [[$method => 'GET']])->content, 'route';
    is $client->get('/', headers => [[origin => $origin], [$method => 'PUT']])->content, 'route';
    is $calls, 3;
};

subtest 'repeated preflight fields reach the app without a request snapshot' => sub {
    my $calls = 0;
    my $app = PAGI::Middleware::CORS->new(origins => [$origin])->wrap(sub {
        ++$calls;
        return Future->done;
    });
    no warnings 'redefine', 'once';
    local *PAGI::HTTPConnection::new = sub { die 'built a connection' };
    local *PAGI::Headers::new = sub { die 'built a snapshot' };
    for my $extra (['Origin', $origin], ['Access-Control-Request-Method', 'PUT']) {
        my $fields = [['origin', $origin], [$method, 'PUT'], $extra];
        $app->({type => 'http', method => 'OPTIONS', headers => $fields}, undef, undef)->get;
    }
    is $calls, 2;
};

subtest 'a reused start event has a separate policy per request' => sub {
    my $start = {type => 'http.response.start', status => 200, trailers => 1, headers => [
        ['set-cookie' => 'a=1'], ['Access-Control-Allow-Origin' => '*'],
        ['vary' => 'Accept, ORIGIN'], ['set-cookie' => 'b=2'], ['Vary' => 'Accept-Encoding, accept'],
        [$allow => $other], ['access-control-allow-credentials' => 'true'],
        ['access-control-expose-headers' => 'X-Private'],
    ]};
    my $body = {type => 'http.response.body', body => 'ok'};
    my $app = PAGI::Middleware::CORS->new(origins => [$origin, $other])->wrap(async sub {
        my (undef, undef, $send) = @_;
        await $send->($start);
        await $send->($body);
    });
    for my $case (
        [[[Origin => $origin]], [$origin]], [[[origin => $other]], [$other]],
        [[[origin => 'https://unlisted.example']], []], [[], []],
        [[[origin => $origin], [Origin => $origin]], []],
    ) {
        my @events;
        $app->({type => 'http', method => 'GET', headers => $case->[0]}, undef,
            sub { push @events, $_[0]; Future->done })->get;
        is $events[0]{trailers}, 1;
        my $fields = PAGI::Headers->new($events[0]{headers});
        is $fields->get_all('set-cookie'), ['a=1', 'b=2'];
        is $fields->get_all('vary'), ['Accept, ORIGIN, Accept-Encoding'];
        is $fields->get_all($allow), $case->[1];
        is $fields->get_all('access-control-allow-credentials'), [];
        is $fields->get_all('access-control-expose-headers'), [];
        is $events[1], exact_ref($body);
    }
    is scalar @{$start->{headers}}, 8;
    is $start->{headers}[1][1], '*';
    is $start->{headers}[2][1], 'Accept, ORIGIN';
};

subtest 'add Vary for missing and denied origins, respect Vary star' => sub {
    my $cors = PAGI::Middleware::CORS->new(origins => [$origin]);
    my $app = $cors->wrap(PAGI::Response->new(headers => [vary => 'Accept']));
    my $client = PAGI::Test::Client->new(app => $app);
    for my $headers ([], [[origin => $other]]) {
        my $res = $client->get('/', headers => $headers);
        is $res->header('vary'), 'Accept, Origin';
        is $res->header($allow), undef;
    }
    my $star = $cors->wrap(PAGI::Response->new(headers => [vary => '*']));
    is(PAGI::Test::Client->new(app => $star)->get('/')->header_all('vary'), ['*']);
};

subtest 'event stream, HTTP refusal and unrelated protocols' => sub {
    my $cors = PAGI::Middleware::CORS->new(origins => [$origin]);
    my $start = {type => 'sse.start', status => 200};
    my $app = $cors->wrap(sub { $_[2]->($start) });
    my $pending = Future->new;
    my $running = $app->({type => 'sse', method => 'GET', headers => [[origin => $origin]]},
        undef, sub {
            is $_[0]{type}, 'sse.start';
            is(PAGI::Headers->new($_[0]{headers})->get_single($allow), $origin);
            return $pending;
        });
    ok !$running->is_ready, 'the send still applies backpressure';
    $pending->fail("gone\n", 'pagi.disconnected');
    is [$running->failure], ["gone\n", 'pagi.disconnected'];
    ok !exists $start->{headers};

    my $refusal = $cors->wrap(PAGI::Response->new(status => 403));
    my $client = PAGI::Test::Client->new(app => $refusal, lowercase_headers => 1);
    my $res = $client->sse('/', headers => [[origin => $origin]]);
    is $res->status, 403;
    is $res->header($allow), $origin;

    my $send = sub { die 'unexpected send' };
    my $pass = $cors->wrap(sub { is $_[2], exact_ref($send); Future->done });
    $pass->({type => $_}, undef, $send)->get for qw(websocket lifespan);
};

subtest 'the example puts CORS outside the error response' => sub {
    skip_all 'the example needs Perl 5.40' if $] < 5.040;
    my $app = do './examples/middleware/cors.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $res = $client->post('/', headers => [[origin => $origin]], body => 'x' x 65_537);
    is $res->status, 413;
    is $res->header($allow), $origin;
    my $ok = $client->post('/', headers => [[origin => $origin]], body => 'hello');
    is $ok->status, 200;
    is $ok->header($allow), $origin;
    my $options = $client->options('/', headers => [[origin => $origin], [$method => 'POST']]);
    is $options->status, 204;
    is $options->header($allow), $origin;
    is $options->header('access-control-max-age'), '86400';
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future;
use JSON::MaybeXS ();
use PAGI::App::Healthcheck;
use PAGI::Exception::HTTP;
use PAGI::Test::Client;
use Test::Lib;
use PAGITest::BrokenException ();

my $app = PAGI::App::Healthcheck->new;
my $res = PAGI::Test::Client->new(app => $app, lowercase_headers => 1)->get('/health');
is $res->status, 200, 'healthy without checks';
is $res->header('content-type'), 'application/json', 'JSON response';
is $res->header('cache-control'), 'no-cache', 'probes revalidate';
my $report = $res->json;
is $report->{status}, 'ok', 'healthy report';
ok defined $report->{timestamp} && $report->{uptime} >= 0, 'timestamp and uptime included';
ok !exists $report->{checks} && !exists $report->{version}, 'optional fields omitted';

my $pending = Future->new;
$app = PAGI::App::Healthcheck->new(version => '1.2', checks => {
    cache => sub { $pending },
    database => sub { die "offline\n" },
    disk => sub { Future->fail("disk full\n") },
    worker => sub { 1 },
});
my $sent = Future->new;
my @events;
my $work = $app->to_app->({type => 'http', method => 'GET'}, undef,
    sub {
        push @events, $_[0];
        return $_[0]{type} eq 'http.response.start' ? Future->done : $sent;
    });
ok !$work->is_ready, 'waits for pending check';
is \@events, [], 'no premature healthy response';
$pending->done(0);
ok !$work->is_ready, 'waits for the report before rethrowing';
$sent->done;
is dies { $work->get }, "offline\n", 'first exception survives later failures';
is $events[0]{status}, 503, 'unhealthy response';
$report = JSON::MaybeXS::decode_json($events[1]{body});
is $report->{status}, 'error', 'aggregate status';
is $report->{version}, '1.2', 'app version';
is $report->{checks}, {
    cache => {status => 'error'},
    database => {status => 'error'},
    disk => {status => 'error'},
    worker => {status => 'ok'},
}, 'false, thrown and failed checks recorded alongside successful checks';

$app = PAGI::App::Healthcheck->new(checks => { db => sub { Future->done(1) } });
is(PAGI::Test::Client->new(app => $app)->get('/')->status, 200, 'successful async check');
like dies { $app->call({type => 'websocket'}, undef, undef)->get }, qr/http/i,
    'refuses a scope that cannot carry an HTTP response';

subtest 'a false return reports an unhealthy service quietly' => sub {
    my $app = PAGI::App::Healthcheck->new(checks => { db => sub { 0 } });
    my $client = PAGI::Test::Client->new(app => $app);
    my $res;
    is warnings { $res = $client->get('/health') }, [];
    is $res->status, 503;
    is $res->json->{checks}, { db => {status => 'error'} };
    is $res->exception, undef;
};

subtest 'a failed Future preserves its exception without formatting it' => sub {
    my $db = Future->new;
    my $error = Local::DatabaseError->new;
    my $called = 0;
    my $app = PAGI::App::Healthcheck->new(checks => {
        db => sub { $db },
        worker => sub { ++$called },
    });
    my @events;
    my $work = $app->to_app->({type => 'http', method => 'GET'}, undef,
        sub { push @events, $_[0]; Future->done });
    ok !$work->is_ready;
    is $called, 0;
    $db->fail($error);
    is dies { $work->get }, exact_ref($error);
    is $error->{calls}, 0;
    is $called, 1;
    is $events[0]{status}, 503;
    my $report = JSON::MaybeXS::decode_json($events[1]{body});
    is $report->{checks}, {db => {status => 'error'}, worker => {status => 'ok'}};
};

subtest 'an HTTP exception reaches the caller without its message entering the report' => sub {
    my $error = PAGI::Exception::HTTP->new(
        status_code => 401, client_message => 'Sign in', cause => 'private detail',
    );
    my $app = PAGI::App::Healthcheck->new(checks => { db => sub { die $error } });
    my $client = PAGI::Test::Client->new(app => $app);
    my $res;
    like warning { $res = $client->get('/health') }, qr/private detail/;
    is $res->status, 503;
    is $res->json->{checks}, { db => {status => 'error'} };
    is $res->exception, exact_ref($error);
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::Exception ();
use JSON::MaybeXS ();
use PAGI::App::Healthcheck;
use PAGI::Exception::HTTP;
use PAGI::Exception::RequestBody;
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
my @events;
my $work = $app->to_app->({type => 'http', method => 'GET'}, undef,
    sub { push @events, $_[0]; Future->done });
ok !$work->is_ready, 'waits for pending check';
is \@events, [], 'no premature healthy response';
$pending->done(0);
$work->get;
is $events[0]{status}, 503, 'unhealthy response';
$report = JSON::MaybeXS::decode_json($events[1]{body});
is $report->{status}, 'error', 'aggregate status';
is $report->{version}, '1.2', 'app version';
is $report->{checks}, {
    cache => {status => 'error'},
    database => {status => 'error', message => 'offline'},
    disk => {status => 'error', message => 'disk full'},
    worker => {status => 'ok'},
}, 'false, thrown and failed checks recorded alongside successful checks';

$app = PAGI::App::Healthcheck->new(checks => { db => sub { Future->done(1) } });
is(PAGI::Test::Client->new(app => $app)->get('/')->status, 200, 'successful async check');
like dies { $app->call({type => 'websocket'}, undef, undef)->get }, qr/http/i,
    'refuses a scope that cannot carry an HTTP response';

subtest 'a broken message cannot stop later checks' => sub {
    my $inner = Local::DatabaseError->new;
    my $bad = Local::DatabaseError->new($inner);
    my $called = 0;
    my $app = PAGI::App::Healthcheck->new(checks => {
        db => sub { die $bad },
        worker => sub { ++$called },
    });
    my $client = PAGI::Test::Client->new(app => $app);
    my $res;
    my $warnings = warnings { $res = $client->get('/health') };
    is $warnings, [];
    is [$called, $bad->{calls}, $inner->{calls}], [1, 1, 0];
    is $res->status, 503 or return;
    is $res->header('content-type'), 'application/json';
    is $res->header('cache-control'), 'no-cache';
    is $res->exception, undef;
    my $report = $res->json;
    is $report->{status}, 'error';
    is $report->{checks}, {db => {status => 'error'}, worker => {status => 'ok'}};
};

subtest 'a pending failure leaves the report intact' => sub {
    my $db = Future->new;
    my $inner = Local::DatabaseError->new;
    my $bad = Local::DatabaseError->new($inner);
    my $called = 0;
    my $app = PAGI::App::Healthcheck->new(checks => {
        db => sub { $db },
        worker => sub { ++$called },
    });
    my @events;
    my $work = $app->to_app->({type => 'http', method => 'GET'}, undef,
        sub { push @events, $_[0]; Future->done });
    ok !$work->is_ready;
    is \@events, [];
    is $called, 0;
    is warnings { $db->fail($bad) }, [];
    is [$called, $bad->{calls}, $inner->{calls}], [1, 1, 0];
    ok $work->is_done or return;
    is $events[0]{status}, 503;
    my $report = JSON::MaybeXS::decode_json($events[1]{body});
    is $report->{checks}, {db => {status => 'error'}, worker => {status => 'ok'}};
};

package Local::Printable {
    use overload bool => sub { 1 }, '""' => sub { $_[0]{text} }, fallback => 1;
}

subtest 'printable messages retain their contents' => sub {
    for my $case (
        ['', ''], ['0', '0'], ["\x{2603}\nline \t\n", "\x{2603}\nline"],
        ['[unprintable Local::DatabaseError]', '[unprintable Local::DatabaseError]'],
    ) {
        my ($text, $expected) = @$case;
        my $error = bless {text => $text}, 'Local::Printable';
        my $app = PAGI::App::Healthcheck->new(checks => {db => sub { die $error }});
        my $res = PAGI::Test::Client->new(app => $app)->get('/health');
        is $res->json->{checks}{db}, {status => 'error', message => $expected};
    }
};

subtest 'HTTP check messages exclude private causes' => sub {
    for my $kind ('throw', 'failed Future', 'categorized failure', 'nested failure') {
        my $bad = Local::DatabaseError->new;
        for my $case (
            [PAGI::Exception::HTTP->new(status_code => 503, client_message => 'Offline',
                cause => 'private detail'), '503 Offline'],
            [PAGI::Exception::HTTP->new(status_code => 401, client_message => 'Sign in',
                cause => 'private detail'), '401 Sign in'],
            [PAGI::Exception::HTTP->new(status_code => 503, cause => $bad),
                '503 Service Unavailable'],
            [PAGI::Exception::HTTP->new(status_code => 503, client_message => 'Offline'),
                '503 Offline'],
            [PAGI::Exception::RequestBody->new(status_code => 400, reason => 'invalid_json',
                cause => 'decoder detail'), '400 Bad Request'],
        ) {
            my ($http, $expected) = @$case;
            my $app = PAGI::App::Healthcheck->new(checks => {
                db => sub {
                    die $http if $kind eq 'throw';
                    return Future->fail($http) if $kind eq 'failed Future';
                    return Future->fail($http, 'storage', 42) if $kind eq 'categorized failure';
                    my $inner = Future::Exception->new($http, 'storage', 42);
                    return Future->fail($inner, 'replica');
                },
                worker => sub { 1 },
            });
            my $res = PAGI::Test::Client->new(app => $app)->get('/health');
            is $res->status, 503, 'the report has its own status';
            is $res->json->{checks}, {
                db => {status => 'error', message => $expected},
                worker => {status => 'ok'},
            }, "$kind reports $expected";
        }
        is $bad->{calls}, 0, "$kind never formats the cause";
    }
};

package Local::CircularFailure {
    use parent -norequire, 'Future::Exception';
    use overload '""' => sub { 'circular failure' }, fallback => 1;
    sub message { $_[0] }
}

subtest 'a circular failure has no public message' => sub {
    my $app = PAGI::App::Healthcheck->new(checks => {
        db => sub { die Local::CircularFailure->new },
    });
    my $client = PAGI::Test::Client->new(app => $app);
    my $timed_out = 0;
    local $SIG{ALRM} = sub { ++$timed_out; die "message lookup timed out\n" };
    alarm 5;
    my $res = $client->get('/health');
    alarm 0;
    ok !$timed_out;
    is $res->json->{checks}{db}, {status => 'error'};
};

done_testing;

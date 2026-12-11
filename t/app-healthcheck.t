use v5.24;
use warnings;
use Test2::V0;
use Future;
use JSON::MaybeXS ();
use PAGI::App::Healthcheck;
use PAGI::Test::Client;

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
done_testing;

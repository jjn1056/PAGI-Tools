use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Middleware::Runtime;
use PAGI::Test::Client;

my $bytes = "\x85\xA0\xC3\xA0\xC9";
my $start = { type => 'http.response.start', status => 200, headers => [['x-original', $bytes]] };
my $body = { type => 'http.response.body', body => $bytes, more => 0 };
my $app = async sub {
    my ($scope, $receive, $send) = @_;
    await $send->($start);
    await $send->($body);
};

my $wrapped = PAGI::Middleware::Runtime->new->wrap($app);
my $client = PAGI::Test::Client->new(app => $wrapped, lowercase_headers => 1);
for (1 .. 5) {
    my $res = $client->get('/');
    my @timings = grep { $_->[0] eq 'x-runtime' } @{ $res->header_pairs };
    is scalar @timings, 1, 'one timing per response';
    like $timings[0][1], qr/\A\d+\.\d{6}\z/, 'seconds to six decimal places';
    is $res->content, $bytes, 'body bytes pass through';
    is $res->header('x-original'), $bytes, 'existing header bytes pass through';
}
is $start->{headers}, [['x-original', $bytes]], 'shared start headers still belong to the app';

my $custom = PAGI::Middleware::Runtime->new(app => $app, header => 'X-Duration', precision => 2);
my $res = PAGI::Test::Client->new(app => $custom, lowercase_headers => 1)->get('/');
like $res->header('x-duration'), qr/\A\d+\.\d{2}\z/, 'custom header and precision';

my @events;
my $capture = sub { push @events, $_[0]; Future->done };
{
    local $start->{headers} = [['X-DuRaTiOn', 'upstream']];
    like warning { $custom->call({type => 'http'}, undef, $capture)->get }, qr/x-duration/i,
        'warns about the existing timing';
    is $events[0]{headers}, [['X-DuRaTiOn', 'upstream']], 'app timing wins regardless of case';
}

my $release_body = Future->new;
my $stream = PAGI::Middleware::Runtime->new->wrap(async sub {
    my (undef, undef, $send) = @_;
    await $send->($start);
    await $release_body;
    await $send->($body);
});
@events = ();
my $running = $stream->({type => 'http'}, undef, $capture);
ok !$running->is_ready, 'stream body still pending';
is scalar @events, 1, 'timed start was forwarded before the body finished';
like $events[0]{headers}[-1][1], qr/\A\d+\.\d{6}\z/, 'time already on the start';
$release_body->done;
$running->get;
is $events[1], exact_ref($body), 'body event forwarded directly';

my $passthrough = PAGI::Middleware::Runtime->new->wrap(sub {
    is $_[2], exact_ref($capture), 'non-HTTP scope receives original sender';
    Future->done;
});
$passthrough->({type => 'websocket'}, undef, $capture)->get;
done_testing;

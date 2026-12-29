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

subtest 'a pending response retains its timing header' => sub {
    my $mw;
    is warnings { $mw = PAGI::Middleware::Runtime->new(header => 'X-First') }, [];
    is $mw->header, 'x-first', 'constructor stores the lowercase name';
    my $gate = Future->new;
    my $timed = $mw->wrap(async sub {
        my ($scope, undef, $send) = @_;
        await $gate if $scope->{path} eq '/held';
        await $send->($start);
    });
    local $start->{headers} = [];
    my @starts;
    my $save = sub { push @starts, shift; Future->done };
    my $running = $timed->({type => 'http', path => '/held'}, undef, $save);
    ok !$running->is_ready;
    my $name = 'X-Next';
    my $result;
    is warnings { $result = $mw->header($name) }, [];
    is $name, 'X-Next', 'the caller keeps the original string';
    is $result, 'x-next', 'setter returns the lowercase name';
    is $mw->header, 'x-next', 'getter returns the lowercase name';
    $timed->({type => 'http', path => '/'}, undef, $save)->get;
    $gate->done;
    $running->get;
    is [map { $_->{headers}[0][0] } @starts], ['x-next', 'x-first'];

    $start->{headers} = [['X-NeXt', 'a'], ['x-next', 'b']];
    my $warnings = warnings { $timed->({type => 'http', path => '/'}, undef, $save)->get };
    is scalar @$warnings, 1;
    is $starts[2]{headers}, [['X-NeXt', 'a'], ['x-next', 'b']], 'both application fields win';

    is $mw->header('X-One', 'X-Two'), 'x-runtime', 'extra arguments reset the Class::Tiny default';
    is $mw->header, 'x-runtime';
};

package Local::CustomRuntime {
    use parent -norequire, 'PAGI::Middleware::Runtime';
    use Class::Tiny { header => 'x-elapsed' };
}
my $elapsed = PAGI::Test::Client->new(app => Local::CustomRuntime->new(app => $app),
    lowercase_headers => 1);
ok defined $elapsed->get('/')->header('x-elapsed'), 'a subclass can supply its own default';

package Local::Timing {
    use parent -norequire, 'PAGI::Middleware::Runtime';
    sub header { return $_[0]{current} }
}
subtest 'overridden header is read for each request' => sub {
    my $mw = Local::Timing->new(app => $app);
    my $client = PAGI::Test::Client->new(app => $mw, lowercase_headers => 1);
    for my $name ('x-one', 'x-two') {
        $mw->{current} = $name;
        ok defined $client->get('/')->header($name);
    }
};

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

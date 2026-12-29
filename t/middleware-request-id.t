use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Middleware::RequestId;
use PAGI::Test::Client;

my $format = qr/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/;
my $start = { type => 'http.response.start', status => 200, headers => [['x-app', 'demo']] };
my $app = async sub {
    my ($scope, $receive, $send) = @_;
    await $send->($start);
    await $send->({ type => 'http.response.body', body => $scope->{'pagi.request_id'}, more => 0 });
};

my $client = PAGI::Test::Client->new(
    app => PAGI::Middleware::RequestId->new->wrap($app), lowercase_headers => 1,
);
my @ids;
for (1 .. 2) {
    my $res = $client->get('/', headers => [['x-request-id', 'client']]);
    like $res->content, $format, 'generates an ID with trust disabled';
    is $res->header_all('x-request-id'), [$res->content], 'scope and response carry the same ID';
    push @ids, $res->content;
}
isnt $ids[0], $ids[1], 'generated per request';
is $start->{headers}, [['x-app', 'demo']], 'reusing a start event does not accumulate IDs';

my @generated_for;
my $mw = PAGI::Middleware::RequestId->new(
    app => $app, header => 'X-Correlation-ID', trust_incoming => 1,
    generator => sub { push @generated_for, $_[0]; return 'local' },
);
$client = PAGI::Test::Client->new(app => $mw, lowercase_headers => 1);
for my $value ('UpStream', '0', '', "\x85\xA0\xC3\xA0\xC9") {
    my $res = $client->get('/', headers => [['X-Correlation-Id', $value]]);
    is $res->content, $value, 'one incoming value preserved byte for byte';
    is $res->header_all('x-correlation-id'), [$value], 'custom header on response';
}
is scalar @generated_for, 0, 'trusted values skip generator';
for my $headers ([], [['X-Correlation-ID', 'a'], ['x-correlation-id', 'a']]) {
    my $res = $client->get('/orders', headers => $headers);
    is $res->status, 200, 'request reaches the app';
    is $res->content, 'local', 'missing or repeated field falls back to generator';
    is $res->header_all('x-correlation-id'), ['local'], 'response carries fallback';
}
is scalar @generated_for, 2, 'one generator call per fallback';
is $generated_for[0]{path}, '/orders', 'generator received original request';
ok !exists $generated_for[0]{'pagi.request_id'}, 'original scope retains its own fields';

subtest 'a new header name takes effect on the next request' => sub {
    my $mw;
    is warnings { $mw = PAGI::Middleware::RequestId->new(header => 'X-First', trust_incoming => 1,
        generator => sub { die 'expected a trusted ID' }) }, [];
    is $mw->header, 'x-first', 'constructor stores the lowercase name';
    my $gate = Future->new;
    my $wrapped = $mw->wrap(async sub {
        my ($scope, undef, $send) = @_;
        await $gate if $scope->{path} eq '/held';
        await $send->({type => 'http.response.start', status => 200});
    });
    my $scope = {type => 'http', headers => [['x-first', 'one'], ['x-next', 'two']]};
    my ($first, $second);
    my $running = $wrapped->({%$scope, path => '/held'}, undef, sub { $first = shift; Future->done });
    ok !$running->is_ready;
    my $name = 'X-Next';
    my $result;
    is warnings { $result = $mw->header($name) }, [];
    is $name, 'X-Next', 'the caller keeps the original string';
    is $result, 'x-next', 'setter returns the lowercase name';
    is $mw->header, 'x-next', 'getter returns the lowercase name';
    $wrapped->({%$scope, path => '/'}, undef, sub { $second = shift; Future->done })->get;
    $gate->done;
    $running->get;
    is $first->{headers}, [['x-first', 'one']];
    is $second->{headers}, [['x-next', 'two']];

    is $mw->header('X-One', 'X-Two'), 'x-request-id', 'extra arguments reset the Class::Tiny default';
    is $mw->header, 'x-request-id';
};

package Local::CustomId {
    use parent -norequire, 'PAGI::Middleware::RequestId';
    use Class::Tiny { header => 'x-custom' };
}
my $custom = Local::CustomId->new(app => $app, trust_incoming => 1);
my $reply = PAGI::Test::Client->new(app => $custom, lowercase_headers => 1)
    ->get('/', headers => [['x-custom', 'incoming']]);
is $reply->header('x-custom'), 'incoming', 'a subclass can supply its own default';

subtest 'each trusted layer reads its own scope without a snapshot' => sub {
    my %options = (trust_incoming => 1, generator => sub { die 'unexpected generation' });
    my ($outer, $inner);
    my $next = PAGI::Middleware::RequestId->new(%options)->wrap(sub {
        $inner = $_[0];
        return Future->done;
    });
    my $stack = PAGI::Middleware::RequestId->new(%options)->wrap(sub {
        my ($scope, $receive, $send) = @_;
        $outer = $scope;
        return $next->({%$scope, headers => [['X-Request-ID', '0']]}, $receive, $send);
    });
    my $scope = {type => 'http', headers => [['x-request-id', 'outer']]};
    no warnings 'redefine', 'once';
    local *PAGI::HTTPConnection::new = sub { die 'built a connection' };
    local *PAGI::Headers::new = sub { die 'built a snapshot' };
    $stack->($scope, undef, undef)->get;
    is $inner->{'pagi.request_id'}, '0';
    is $outer->{'pagi.request_id'}, 'outer';
    is $scope, {type => 'http', headers => [['x-request-id', 'outer']]};
};

my $pass = PAGI::Middleware::RequestId->new(generator => sub { die 'unexpected generation' });
for my $type (qw(websocket sse lifespan)) {
    my $scope = { type => $type };
    my $receive = sub { die };
    my $send = sub { die };
    $pass->wrap(sub {
        is [@_], [map { exact_ref($_) } $scope, $receive, $send], "$type passes through";
        return Future->done;
    })->($scope, $receive, $send)->get;
}

subtest 'runnable middleware example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    my $wrapped = do './examples/middleware/request-id.pl' or die $@ || $!;
    my $example = PAGI::Test::Client->new(app => $wrapped);
    my $res = $example->get('/', headers => [['x-request-id', 'from-proxy']]);
    is $res->header('x-request-id'), 'from-proxy', 'trusted ID';
    is $res->content, "from-proxy\n", 'visible to example app';
    $res = $example->get('/', headers => [['x-request-id', 'a'], ['x-request-id', 'a']]);
    like $res->header('x-request-id'), $format, 'duplicate gets a fresh ID';
    is $res->content, $res->header('x-request-id') . "\n", 'example receives fallback too';
};
done_testing;

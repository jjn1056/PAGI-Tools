use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Headers;
use PAGI::Test::Client;
use PAGI::Middleware::HTTPSRedirect;

my $class = 'PAGI::Middleware::HTTPSRedirect';
for my $option (qw(redirect_code exclude hsts hsts_max_age refuses)) {
    like dies { $class->new($option => 1) }, qr/unknown option/, "reject $option";
}

my $never = sub { die 'unexpected call' };
my $redirect = $class->new(app => $never, refuse => $never);
my $client = PAGI::Test::Client->new(app => $redirect->to_app, root_path => '/reports');
for my $method (qw(get post sse)) {
    my $res = $client->$method('/reports/a%2Fb?q=a+b&q=c%23d', headers => {host => 'Chat.Example:80'});
    is $res->status, 307, "$method redirects";
    is $res->header_all('location'), ['https://Chat.Example/reports/a%2Fb?q=a+b&q=c%23d'];
    is $res->header('strict-transport-security'), undef;
}

for my $scope (
    {type => 'http', scheme => 'https'}, {type => 'sse', scheme => 'https'},
    {type => 'http', method => 'OPTIONS', path => '*'},
    {type => 'websocket', scheme => 'ws'}, {type => 'lifespan'}, {type => 'custom'},
) {
    my $seen;
    my $send = sub { die 'unexpected send' };
    my $app = $class->new(refuse => $never)->wrap(sub { $seen = [@_]; Future->done });
    $app->($scope, $never, $send)->get;
    is $seen, [exact_ref($scope), exact_ref($never), exact_ref($send)], 'no redirect or wrapping';
}

my $host = [['host', 'shop.test']];
for my $case (
    [{raw_path => '/only'}, '/only'],
    [{raw_path => '//other.example/a'}, '/other.example/a'],
    [{path => "/caf\x{e9}", root_path => '/shop'}, '/shop/caf%C3%A9'],
    [{raw_path => "/\x85\xA0\xC3\xA0\xC9", query_string => 'q=a?b#'}, '/%85%A0%C3%A0%C9?q=a?b%23'],
    [{headers => [['Host', '[2001:db8::80]']], path => '/'}, '/', '[2001:db8::80]'],
    [{headers => [['Host', 'Shop.test:00443']], path => '/'}, '/', 'Shop.test'],
    [{headers => [['Host', 'Shop.test:08080']], path => '/'}, '/', 'Shop.test:08080'],
) {
    my ($extra, $target, $authority) = @$case;
    $authority //= 'shop.test';
    my $scope = {type => 'http', headers => $host, %$extra};
    my @sent;
    my $gate = Future->new;
    my $result = $redirect->call($scope, $never, sub {
        push @sent, $_[0];
        return $_[0]{type} eq 'http.response.start' ? Future->done : $gate;
    });
    is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
    is $sent[0]{status}, 307, 'defaults to HTTP';
    my $headers = PAGI::Headers->new($sent[0]{headers});
    is $headers->get_all('location'), ["https://$authority$target"];
    ok !$result->is_ready;
    my $error = bless {}, 'Local::WriteFailure';
    $gate->fail($error);
    is scalar $result->failure, exact_ref($error);
    is scalar @sent, 2;
}

for my $change (
    {headers => []}, {headers => [['host', 'a'], ['Host', 'a']]},
    {headers => [['host', 'bad@host']]}, {path => undef}, {path => ''},
    {path => 'relative'}, {root_path => '/shop', path => 'relative'},
    {root_path => '/shop', path => ''}, {path => 'https://other.test/'}, {raw_path => ''}, {path => '*'},
) {
    for my $type (qw(http sse)) {
        my $scope = {type => $type, method => 'GET', path => '/', server => ['testserver',80],
                     headers => $host, %$change};
        my @sent;
        $class->new(app => $never)->call($scope, $never, sub { push @sent, $_[0]; Future->done })->get;
        is $sent[0]{status}, 400, 'no server fallback or non-path target';
        is(PAGI::Headers->new($sent[0]{headers})->get_all('location'), []);
    }
}
done_testing;

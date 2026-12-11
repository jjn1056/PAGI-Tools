use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

my $conn = PAGI::HTTPConnection->new(scope => {
    type => 'http', scheme => 'https', headers => [['Host', 'shop.example:8443']],
    server => ['127.0.0.1', 80], root_path => '/store', raw_path => '//a%2fb',
    query_string => 'tag=a+b&tag=%2f',
});
my $uri = $conn->uri;
is $conn->scheme, 'https', 'explicit request scheme';
is $conn->server, ['127.0.0.1', 80], 'server endpoint is independent of Host';
is $conn->root_path, '/store', 'decoded mount prefix';
isa_ok($uri, 'URI');
is "$uri", 'https://shop.example:8443//a%2fb?tag=a+b&tag=%2f', 'preserve path and query on the supplied Host';
is $conn->request_uri, '/a%2fb?tag=a+b&tag=%2f', 'standalone request target still collapses leading slashes';
is scalar $uri->query_param('tag'), 'a b', 'standard URI query API';
$uri->query_param(page => 2);
is $conn->uri->query, 'tag=a+b&tag=%2f', 'editing a URI leaves the request alone';
my $base = $conn->base_uri;
isa_ok($base, 'URI');
is "$base", 'https://shop.example:8443/store/', 'base ends at mount and omits query';
$base->host('other.example');
is $conn->base_uri->host, 'shop.example', 'base is caller-owned too';

for my $case (
    ['http',      undef,   ['example.org', 80], 'http://example.org'],
    ['sse',       'https', ['::1', 443],        'https://[::1]'],
    ['websocket', undef,   ['::1', 9000],       'ws://[::1]:9000'],
    ['websocket', 'wss',   ['[::1]', 443],      'wss://[::1]'],
) {
    my ($type, $scheme, $server, $origin) = @$case;
    my $connection = PAGI::HTTPConnection->new(scope => {
        type => $type, scheme => $scheme, server => $server,
        root_path => "/caf\x{e9}", path => '/100% off',
    });
    is $connection->uri->as_string, "$origin/caf%C3%A9/100%25%20off", "$origin uses encoded fallback path";
    is $connection->base_uri->as_string, "$origin/caf%C3%A9/", "$origin uses UTF-8 mount with one trailing slash";
}
my $raw = PAGI::HTTPConnection->new(scope => {
    headers => [['host', 'h']], raw_path => "/a?#\xE9", query_string => "q=x?#\xE9",
});
is $raw->uri->as_string, 'http://h/a%3F%23%E9?q=x?%23%E9', 'component delimiters and non-ASCII bytes stay in their components';
is $raw->base_uri->as_string, 'http://h/', 'empty mount uses root slash';
my $octet = "\xE9";
utf8::upgrade($octet);
my $upgraded = PAGI::HTTPConnection->new(scope => {
    server => ['h', 80], raw_path => "/$octet", query_string => "q=$octet",
});
is $upgraded->uri->as_string, 'http://h/%E9?q=%E9', 'Perl UTF-8 flag on raw bytes cannot change the URL';
for my $scope ({}, {server => ['/tmp/app.sock', undef]}) {
    my $partial = PAGI::HTTPConnection->new(scope => {%$scope, path => '/'});
    like dies { $partial->uri }, qr/authority/i, 'a scope without a network authority still supports ordinary readers';
    is $partial->path, '/', 'path remains available';
}
my $ambiguous = PAGI::HTTPConnection->new(scope => {path => '/', headers => [['Host', 'a'], ['host', 'b']]});
ok dies { $ambiguous->uri }, 'two Host fields cannot select an authority';
my $no_path = PAGI::HTTPConnection->new(scope => {headers => [['host', 'h']]});
is $no_path->root_path, '', 'empty root by default';
is $no_path->server, undef, 'server endpoint is optional';
like dies { $no_path->uri }, qr/no path/, 'request URI requires a path';

{
    package Local::MountedConnection;
    use parent 'PAGI::HTTPConnection';
    sub scheme    { 'https' }
    sub server    { ['public.example', 443] }
    sub root_path { '/reports' }
}
my $mounted = Local::MountedConnection->new(scope => {path => '/orders'});
is $mounted->uri->as_string, 'https://public.example/reports/orders', 'URI uses all three overrides';
is $mounted->base_uri->as_string, 'https://public.example/reports/', 'mount base uses the same overrides';
is $mounted->request_uri, '/reports/orders', 'prepared fallback uses overridden root';
my $encoded = Local::MountedConnection->new(scope => {raw_path => '/original/a%2Fb'});
is $encoded->uri->path, '/original/a%2Fb', 'supplied raw path takes precedence over fallback';

subtest 'pagination example under a mount' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    require PAGI::App::URLMap;
    my $app = do './examples/request/uri.pl' or die $@ || $!;
    my $map = PAGI::App::URLMap->new->mount('/reports' => $app);
    my $client = PAGI::Test::Client->new(app => $map->to_app, root_path => '/shop');
    is $client->get('/shop/reports/orders?tag=paid&page=2')->json, {
        current => 'http://testserver/shop/reports/orders?tag=paid&page=2',
        next    => 'http://testserver/shop/reports/orders?tag=paid&page=3',
        base    => 'http://testserver/shop/reports/',
    }, 'pagination links stay in the mounted app';
};
done_testing;

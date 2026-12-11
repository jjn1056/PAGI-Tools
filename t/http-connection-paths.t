use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

my $scope = {
    root_path => '/shop', path => '/orders/a/b', raw_path => '/shop/orders/a%2Fb',
    query_string => 'tag=a+b&tag=%2f',
};
my $conn = PAGI::HTTPConnection->new(scope => $scope);
%$scope = (path => '/rewritten');
is $conn->path, '/orders/a/b', 'decoded path below the mount';
is $conn->raw_path, '/shop/orders/a%2Fb', 'original encoding across the mount';
is $conn->request_uri, '/shop/orders/a%2Fb?tag=a+b&tag=%2f', 'original target including query bytes';

$conn = PAGI::HTTPConnection->new(scope => { root_path => '/shop/', path => "/caf\x{e9}/a b" });
is $conn->raw_path, '/shop/caf%C3%A9/a%20b', 'UTF-8 fallback joins the mount once';
is $conn->request_uri, $conn->raw_path, 'empty query adds no delimiter';

my $raw = "//a?%2F\\\r\n#\x85\xA0\xC3\xA0\xC9";
$conn = PAGI::HTTPConnection->new(scope => { raw_path => $raw, query_string => "q=a?b#\n" });
is $conn->raw_path, $raw, 'supplied bytes stay verbatim';
like dies { $conn->path }, qr/this scope has no path/, 'raw bytes alone cannot supply decoded path';
is $conn->request_uri, '/a%3F%2F%5C%0D%0A%23%85%A0%C3%A0%C9?q=a?b%23%0A',
    'URI escapes each part and has one leading slash';

$conn = PAGI::HTTPConnection->new(scope => { root_path => '/shop', headers => [['host', 'localhost']] });
is $conn->headers->get_single('Host'), 'localhost', 'partial scope can still read headers';
for my $reader (qw(path raw_path request_uri)) {
    like dies { $conn->$reader }, qr/this scope has no path at .*http-connection-paths\.t line /,
        "$reader reports the missing path to its caller";
}

my $query = q{a=1&b=x:y/z?w;v=(1)!*'+,$@~%2F};
for my $field (qw(raw_path query_string)) {
    like dies { PAGI::HTTPConnection->new(scope => { $field => "\xE9\x{263A}" }) },
        qr/$field.*bytes/, "wide character in $field is rejected";
}
my $wire = PAGI::HTTPConnection->new(scope => { raw_path => "/caf\xC3\xA9", query_string => 'q=%E2%98%BA' });
is $wire->request_uri, '/caf%C3%A9?q=%E2%98%BA', 'raw path bytes and percent-encoded query escape once';
is $wire->query_param('q'), "\x{263A}", 'decoded reader agrees';
is $wire->query_param('q', raw => 1), "\xE2\x98\xBA", 'raw reader gets UTF-8 bytes';
for my $type (qw(http websocket sse)) {
    my $mounted = PAGI::HTTPConnection->new(scope => {
        type => $type, root_path => "/caf\x{e9}", path => '/users', query_string => $query,
    });
    is $mounted->request_uri, "/caf%C3%A9/users?$query", "$type preserves query delimiters and encodes the mount";
}

subtest 'mounted example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/connection-paths.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app, root_path => '/shop');
    is $client->get('/shop/orders/a%2Fb?view=short')->json, {
        scheme => 'http', server => ['testserver', 80], root_path => '/shop',
        path => '/orders/a/b', raw_path => '/shop/orders/a%2Fb',
        request_uri => '/shop/orders/a%2Fb?view=short',
    }, 'handler can read both the routed path and original target';
};
done_testing;

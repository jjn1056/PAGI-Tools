use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::App::URLMap;
use PAGI::App::WrapPSGI;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;

my $env;
my $bridge = PAGI::App::WrapPSGI->new(psgi_app => sub {
    ($env) = @_;
    return [200, ['Content-Type' => 'text/plain'], ['ok']];
});
my $map = PAGI::App::URLMap->new->mount('/legacy' => $bridge);
my $client = PAGI::Test::Client->new(app => $map);

sub capture {
    my $scope = {type => 'http', method => 'GET', path => '/', headers => [],
        'pagi.connection' => PAGI::Test::ConnectionState->new, @_};
    $bridge->call($scope, sub { Future->done({type => 'http.request'}) }, sub { Future->done })->get;
    return $env;
}

subtest 'the mount splits decoded bytes and preserves the original request target' => sub {
    is $client->get('/legacy/orders/a%2Fb?tag=a+b')->status, 200;
    is [@$env{qw(REQUEST_METHOD SCRIPT_NAME PATH_INFO REQUEST_URI QUERY_STRING)}],
        ['GET', '/legacy', '/orders/a/b', '/legacy/orders/a%2Fb?tag=a+b', 'tag=a+b'];
    is [@$env{qw(SERVER_PROTOCOL SERVER_NAME SERVER_PORT REMOTE_ADDR REMOTE_PORT)}],
        ['HTTP/1.1', 'testserver', 80, '127.0.0.1', 12345];
    $env->{'example.first_only'} = 1;
    for my $case (
        ['', '/'], ['/', '/'], ['/caf%C3%A9', "/caf\xC3\xA9"],
        ['/caf%E9', "/caf\xE9"], ['/%FF+a%2Fb', "/\xFF+a/b"],
    ) {
        my $target = '/legacy' . $case->[0];
        is $client->get($target)->status, 200;
        ok !exists $env->{'example.first_only'}, 'fresh environment';
        is [$env->{PATH_INFO}, $env->{REQUEST_URI}], [$case->[1], $target];
        ok !utf8::is_utf8($env->{PATH_INFO}), 'decoded bytes';
    }
};

subtest 'current path takes priority over stale bytes, raw target keeps its spelling' => sub {
    my $rewrite = capture(root_path => '/legacy', raw_path => '/legacy/%E9', path => '/new');
    is [@$rewrite{qw(PATH_INFO REQUEST_URI)}], ['/new', '/legacy/%E9'];
    my $similar = capture(root_path => '/legacy', raw_path => '/legacy/%C3%A9',
        path => "/\x{C3}\x{A9}");
    is $similar->{PATH_INFO}, "/\xC3\x83\xC2\xA9",
        'a rewrite can look like the original UTF-8 octets';
    my $fallback = capture(root_path => '/legacy', path => "/caf\x{E9}");
    is [@$fallback{qw(PATH_INFO REQUEST_URI)}], ["/caf\xC3\xA9", '/legacy/caf%C3%A9'];
    my $mounted = capture(root_path => "/\x{65e5}", path => "/\xFF", raw_path => '/%E6%97%A5/%FF');
    is [@$mounted{qw(SCRIPT_NAME PATH_INFO)}], ["/\xE6\x97\xA5", "/\xFF"];
    my $double = capture(raw_path => '//a%2fb', path => '//a/b', query_string => 'q=%2f');
    is $double->{REQUEST_URI}, '//a%2fb?q=%2f';
    my $star = capture(method => 'OPTIONS', path => '*');
    is [@$star{qw(SCRIPT_NAME PATH_INFO REQUEST_URI QUERY_STRING)}], ['', '', '*', ''];
};

subtest 'the listener and Host have separate roles' => sub {
    my $unix = capture(server => ['/tmp/test.sock', undef], scheme => 'https', http_version => '2',
        headers => [['host', 'shop.test']]);
    is [@$unix{qw(SERVER_NAME SERVER_PORT HTTP_HOST SERVER_PROTOCOL psgi.url_scheme)}],
        ['localhost', 443, 'shop.test', 'HTTP/2', 'https'];
    ok !exists $unix->{REMOTE_ADDR} && !exists $unix->{REMOTE_PORT};
    my $missing = capture();
    is [@$missing{qw(SERVER_NAME SERVER_PORT)}], ['localhost', 80];
    is fileno($missing->{'psgi.errors'}), fileno(STDERR);
    is [@$missing{qw(psgi.version psgi.streaming psgi.nonblocking psgi.run_once
        psgi.multithread psgi.multiprocess psgi.url_scheme)}], [[1,1], 1, 0, 0, 0, 0, 'http'];
};

subtest 'underscore names cannot supply CGI values, including when sent alone' => sub {
    my @skip = (['X_User', 'ignored'], ['Content_Length', '9'], ['Content_Type', 'bogus']);
    my $alone = capture(headers => \@skip);
    ok !exists $alone->{$_}, "no $_" for qw(HTTP_X_USER CONTENT_LENGTH CONTENT_TYPE);
    my @keep = (['X-User', 'alice'], ['Content-Length', '0'], ['content-type', 'text/plain']);
    for my $pairs ([@skip, @keep], [@keep, @skip]) {
        push @$pairs, ['Accept', 'text/html'], ['accept', 'application/json'],
            ['Cookie', 'a=1; b=2'], ['X-Bytes', "\x85\xA0\xC3\xA0\xC9"], ['X-Tag', '0'], ['x-tag', 'two'];
        my $before = [map { [@$_] } @$pairs];
        my $both = capture(headers => $pairs);
        is [@$both{qw(HTTP_X_USER CONTENT_LENGTH CONTENT_TYPE HTTP_ACCEPT HTTP_COOKIE)}],
            ['alice', '0', 'text/plain', 'text/html, application/json', 'a=1; b=2'];
        ok !exists $both->{HTTP_CONTENT_LENGTH} && !exists $both->{HTTP_CONTENT_TYPE};
        is $both->{HTTP_X_BYTES}, "\x85\xA0\xC3\xA0\xC9";
        is $both->{HTTP_X_TAG}, '0, two';
        is $pairs, $before;
    }
};

done_testing;

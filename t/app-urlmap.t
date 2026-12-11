use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::App::URLMap;
use PAGI::Response::Text;
use PAGI::Test::Client;

my $map = PAGI::App::URLMap->new;
my ($seen, $recv, $sent);
my $receive = sub { die 'unexpected receive' };
my $send = sub { Future->done };
my $pending = Future->new;
my $child = sub { ($seen, $recv, $sent) = @_; return $pending };
$map->mount('api/' => $child);
my $early = $map->to_app;
$map->map({ '/api/v2' => PAGI::Response::Text->new(content => 'version two') });
my $app = $map->to_app;
my $client = PAGI::Test::Client->new(app => $app);
is $client->get('/api/v2/orders')->content, 'version two', 'longest segment prefix wins';
my $miss = $client->get('/apix');
is [$miss->status, $miss->content], [404, 'Not Found'], 'a partial segment misses';

my $scope = { type => 'http', path => '/api/v2', root_path => '/outer',
    raw_path => '/outer/%61pi/v2', query_string => 'tag=a+b',
    'pagi.routing' => {}, 'pagi.connection' => {}, state => {} };
my $running = $early->($scope, $receive, $send);
ok !$running->is_ready, 'compiled map waits for its original target';
is $seen->{path}, '/v2', 'later mount does not affect an earlier compiled app';
is $seen->{root_path}, '/outer/api', 'mount extends existing root';
is $seen->{raw_path}, $scope->{raw_path}, 'wire spelling retained';
is $seen->{query_string}, 'tag=a+b', 'query retained';
for my $key (qw(pagi.routing pagi.connection state)) {
    is $seen->{$key}, exact_ref($scope->{$key}), "$key retained by identity";
}
is $recv, exact_ref($receive), 'original receiver';
is $sent, exact_ref($send), 'original sender';
is [$scope->{path}, $scope->{root_path}], ['/api/v2', '/outer'], 'parent scope intact';
$pending->done;
$running->get;
$early->({ %$scope, path => '/api' }, $receive, $send)->get;
is $seen->{path}, '/', 'exact mount gets slash';

my $default = PAGI::App::URLMap->new(default => $child)->to_app;
$default->($scope, $receive, $send)->get;
is $seen, exact_ref($scope), 'default receives original scope';
my $non_http = {type => 'websocket', path => '/api/ws'};
$early->($non_http, $receive, $send)->get;
is $seen->{path}, '/ws', 'matched non-HTTP scope goes to its app';
for my $type (qw(websocket sse lifespan)) {
    my $other = { type => $type, path => '/missing' };
    $default->($other, $receive, $send)->get;
    is $seen, exact_ref($other), "$type can use an explicit default";
    like dies { $app->($other, $receive, sub { die 'unexpected response' })->get },
        qr/URLMap has no default for scope type '$type'/, "$type miss emits no HTTP response";
}
my $root = PAGI::App::URLMap->new->mount('/' => $child)->to_app;
$root->($scope, $receive, $send)->get;
is [$seen->{path}, $seen->{root_path}], ['/api/v2', '/outer'], 'root mount retains both paths';
like dies { $map->mount('/bad' => 'PAGI::Response::Text') }, qr/code reference/, 'package name is not an app';
like dies { PAGI::App::URLMap->new(default => {}) }, qr/code reference/, 'default uses same app contract';
{
    package Local::BrokenProvider;
    sub to_app { return {} }
}
like dies { $map->mount('/bad' => bless({}, 'Local::BrokenProvider')) },
    qr/to_app must return a code reference/, 'invalid provider result rejected at registration';

my $inner = PAGI::App::URLMap->new->mount('/v1' => $child);
my $outer = PAGI::App::URLMap->new->mount('/api' => $inner)->to_app;
$outer->({ %$scope, path => '/api/v1/orders', root_path => '/outer/',
    raw_path => '/outer/api/v1/orders' }, $receive, $send)->get;
is [$seen->{path}, $seen->{root_path}, $seen->{raw_path}],
    ['/orders', '/outer/api/v1', '/outer/api/v1/orders'], 'nested maps join a server prefix once';

subtest 'mounted health and path example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    my $example = do './examples/app/urlmap.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $example);
    my @lines;
    local $SIG{__WARN__} = sub { push @lines, @_ };
    is $client->get('/health')->json->{status}, 'ok', 'healthcheck mounted';
    is $client->get('/api/orders/a%2Fb?view=short')->json, {
        scheme => 'http', server => ['testserver', 80], root_path => '/api',
        path => '/orders/a/b', raw_path => '/api/orders/a%2Fb', request_uri => '/api/orders/a%2Fb?view=short',
    }, 'mounted handler sees both path shapes';
    like $lines[-1], qr{\AGET /api/orders/a%2Fb\?view=short 200 }, 'outer logger sees the same target';
};
done_testing;

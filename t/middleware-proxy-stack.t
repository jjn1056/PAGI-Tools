use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Headers;
use PAGI::HTTPConnection;
use PAGI::Middleware::AccessLog;
use PAGI::Middleware::HTTPSRedirect;
use PAGI::Middleware::Maintenance;
use PAGI::Middleware::ReverseProxy;
use PAGI::Middleware::SecurityHeaders;
use PAGI::Middleware::TrustedHosts;
use PAGI::Response::Text;
use PAGI::Test::Client;
use PAGI::Utils qw(with_middleware);

my $hsts = 'max-age=31536000; includeSubDomains';
my @lines;
my ($seen, $uri);
my $route = async sub {
    my ($scope, $receive, $send) = @_;
    $seen = $scope;
    $uri = PAGI::HTTPConnection->new(scope => $scope)->uri;
    my $headers = $scope->{path} eq '/custom' ? [['strict-transport-security', 'max-age=300']] : [];
    if ($scope->{type} eq 'http') {
        await PAGI::Response::Text->new(content => "$uri", headers => $headers)->call(@_);
    } elsif ($scope->{type} eq 'sse') {
        await $send->({type => 'sse.start', headers => $headers});
        await $send->({type => 'sse.close'});
    } else {
        await $send->({type => 'websocket.close', code => 1000});
    }
};

sub stack {
    my (@hosts) = @_;
    return with_middleware(
        $route,
        PAGI::Middleware::ReverseProxy->new(trusted_proxies => ['127.0.0.1']),
        PAGI::Middleware::AccessLog->new(format => 'common', logger => sub { push @lines, @_ }),
        PAGI::Middleware::TrustedHosts->new(hosts => \@hosts),
        PAGI::Middleware::HTTPSRedirect->new,
        PAGI::Middleware::SecurityHeaders->new(strict_transport_security => $hsts),
        PAGI::Middleware::Maintenance->new(enabled => 1, bypass_ips => ['203.0.113.9']),
    );
}

my $public = 'shop.example.com:8443';
my $app = stack($public);
my $client = PAGI::Test::Client->new(app => $app);
my $headers = [
    ['host', $public], ['x-forwarded-proto', 'https'],
    ['x-forwarded-host', 'other.example'], ['x-forwarded-host', 'internal'],
    ['x-forwarded-port', '80'], ['x-forwarded-port', '4444'],
    ['forwarded', 'host=internal;proto=http'], ['x-forwarded-prefix', '/ignored'],
];
my $all = [@$headers, ['x-forwarded-for', '203.0.113.9']];
my $res = $client->get('/rooms/7', headers => $all);
is [$res->status, $res->header('location'), "$uri"],
    [200, undef, 'https://shop.example.com:8443/rooms/7'], 'secure call bypasses maintenance';
is $seen->{headers}, $all, 'no header rewrites';
is $seen->{server}, ['testserver', 80], 'listener address survives';
is $seen->{'pagi.original_client'}, ['127.0.0.1', 12345];
like $lines[0], qr/\A203\.0\.113\.9 /, 'access log sees the public address';
is $res->header_all('strict-transport-security'), [$hsts];
is $client->get('/custom', headers => $all)->header_all('strict-transport-security'), ['max-age=300'];
is $client->get('/rooms/7', headers => $headers)->status, 503, 'proxy address has no bypass';
is scalar @lines, 3;

for my $type (qw(sse websocket)) {
    my $scheme = $type eq 'sse' ? 'https' : 'wss';
    for my $path ('/rooms/7', '/custom') {
        my @sent;
        my $scope = {type => $type, path => $path, headers => $all, client => ['127.0.0.1', 12345],
                     server => ['internal', 80], scheme => $type eq 'sse' ? 'http' : 'ws'};
        $app->($scope, sub { die 'unexpected read' }, sub { push @sent, $_[0]; Future->done })->get;
        is "$uri", "$scheme://$public$path", "$type sees the public URI";
        is $seen->{server}, exact_ref($scope->{server});
        is $seen->{headers}, exact_ref($all);
        if ($type eq 'sse') {
            is $sent[0]{type}, 'sse.start';
            my $fields = PAGI::Headers->new($sent[0]{headers});
            is $fields->get_all('strict-transport-security'), [$path eq '/custom' ? 'max-age=300' : $hsts];
        }
    }
}
is scalar @lines, 3, 'only HTTP is logged';

for my $case (
    ['example.com', 'example.com:80', undef],
    ['example.com', 'example.com', 'example.com'],
    ['example.com:80', 'example.com:80', 'example.com'],
    ['example.com:443', 'example.com:443', 'example.com'],
    ['example.com:8080', 'example.com:8080', 'example.com:8080'],
    ['[2001:db8::1]:80', '[2001:db8::1]:80', '[2001:db8::1]'],
    ['[2001:db8::1]:8443', '[2001:db8::1]:8443', '[2001:db8::1]:8443'],
) {
    my ($allowed, $host, $target) = @$case;
    my $scope = {type => 'http', path => '/', method => 'GET', headers => [['Host', $host]]};
    @lines = ();
    my @sent;
    stack($allowed)->($scope, sub { die }, sub { push @sent, $_[0]; Future->done })->get;
    is $sent[0]{status}, defined $target ? 307 : 400, "check $host before redirect";
    my $fields = PAGI::Headers->new($sent[0]{headers});
    is $fields->get_all('location'), defined $target ? ["https://$target/"] : [];
    is $scope->{headers}, [['Host', $host]], 'preserves incoming authority';
    is scalar @lines, 1;
}
done_testing;

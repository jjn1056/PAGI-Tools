#!/usr/bin/env perl
# Run on loopback only. A local client stands in for the proxy.
# See examples/README.md for the requests to try.
use v5.40;
use PAGI::HTTPConnection;
use PAGI::Middleware::HTTPSRedirect;
use PAGI::Middleware::ReverseProxy;
use PAGI::Middleware::TrustedHosts;
use PAGI::Response::Text;
use PAGI::Utils qw(with_middleware);

my $secure = PAGI::Middleware::HTTPSRedirect->new->wrap(sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $uri = PAGI::HTTPConnection->new(scope => $scope)->uri;
    return PAGI::Response::Text->new(content => "$uri\n")->call($scope, $receive, $send);
});

my $routes = sub ($scope, $receive, $send) {
    if ($scope->{type} eq 'http' && $scope->{path} eq '/health') {
        return PAGI::Response::Text->new(content => "ok\n")->call($scope, $receive, $send);
    }
    return $secure->($scope, $receive, $send);
};

with_middleware(
    $routes,
    PAGI::Middleware::ReverseProxy->new(trusted_proxies => ['127.0.0.1', '::1']),
    PAGI::Middleware::TrustedHosts->new(hosts => ['chat.example.com', 'shop.example.com:8443']),
);

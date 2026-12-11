#!/usr/bin/env perl
#   pagi-server --app examples/request/uri.pl --port 5000
#   curl 'http://localhost:5000/orders?tag=paid&page=2'

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $page = $conn->query_param('page') // 1;
    $page = 1 unless $page =~ /\A[1-9][0-9]*\z/;
    my $next = $conn->uri;
    $next->query_param(page => $page + 1);

    await PAGI::Response::JSON->new(content => {
        current => $conn->uri->as_string,
        next    => $next->as_string,
        base    => $conn->base_uri->as_string,
    })->call($scope, $receive, $send);
};
$app;

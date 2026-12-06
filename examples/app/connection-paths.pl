#!/usr/bin/env perl
#   pagi-server --app examples/app/connection-paths.pl --port 5000
#   curl 'http://localhost:5000/orders/a%2Fb?view=short'

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    await PAGI::Response::JSON->new(content => {
        path => $conn->path, raw_path => $conn->raw_path, request_uri => $conn->request_uri,
    })->call($scope, $receive, $send);
};

$app;

#!/usr/bin/env perl
#   pagi-server --app examples/app/connection-content-type.pl --port 5000
#   curl -H 'Content-Type: text/plain; charset=UTF-8' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $headers = $conn->headers;
    await PAGI::Response::JSON->new(content => {
        type => $headers->content_type,
        parameters => $headers->content_type_parameters,
    })->call($scope, $receive, $send);
};

$app;

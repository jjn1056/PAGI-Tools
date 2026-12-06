#!/usr/bin/env perl
# This endpoint echoes a request ID supplied by the caller. It requires
# exactly one X-Request-ID field, even when two fields agree.
#
#   pagi-server --app examples/app/request-id.pl --port 5000
#   curl -i -H 'X-Request-ID: abc' http://localhost:5000/
#   curl -i -H 'X-Request-ID: abc' -H 'X-Request-ID: abc' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response;
use PAGI::Response::Text;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $id = $conn->headers->get_single('x-request-id');
    my $response = defined $id
        ? PAGI::Response->new(content_type => 'application/octet-stream', content => "$id\n")
        : PAGI::Response::Text->new(status => 400, content => "Send one X-Request-ID field.\n");
    await $response->call($scope, $receive, $send);
};

$app;

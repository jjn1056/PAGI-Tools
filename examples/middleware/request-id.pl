#!/usr/bin/env perl
# Run this example behind a proxy that supplies the request ID. The app
# can read the chosen ID from the scope and the caller sees it in the header.
#
#   pagi-server --app examples/middleware/request-id.pl --port 5000
#   curl -i http://localhost:5000/
#   curl -i -H 'X-Request-ID: orders-42' http://localhost:5000/
#   curl -i -H 'X-Request-ID: a' -H 'X-Request-ID: a' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Middleware::RequestId;
use PAGI::Response;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $id = $scope->{'pagi.request_id'};
    await PAGI::Response->new(
        content_type => 'application/octet-stream',
        content => "$id\n",
    )->call($scope, $receive, $send);
};

PAGI::Middleware::RequestId->new(trust_incoming => 1)->wrap($app);

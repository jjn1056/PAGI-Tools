#!/usr/bin/env perl
# Inspect the request a router would receive from an HTML form or API client.
#
#   pagi-server --app examples/middleware/method-override.pl --port 5000
#   curl -d 'title=milk' 'http://localhost:5000/notes/1?_method=PATCH'
#   curl -X POST -H 'X-HTTP-Method-Override: DELETE' http://localhost:5000/notes/1

use v5.40;
use Future::AsyncAwait;
use PAGI::Middleware::MethodOverride;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    await PAGI::Response::JSON->new(content => {
        method   => $scope->{method},
        original => $scope->{'pagi.original_method'},
    })->call($scope, $receive, $send);
};

PAGI::Middleware::MethodOverride->new->wrap($app);

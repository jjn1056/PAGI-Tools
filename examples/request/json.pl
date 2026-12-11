#!/usr/bin/env perl
#   pagi-server --app examples/request/json.pl --port 5000
#   curl --json '{"order":42}' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use JSON::MaybeXS ();
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;

my $decoder = JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1, max_depth => 32);
my $app = async sub ($scope, $receive, $send) {
    my $request = PAGI::Request->new(scope => $scope, receive => $receive);
    my $value = await $request->json(decoder => $decoder);
    await PAGI::Response::JSON->new(content => $value)->call($scope, $receive, $send);
};

PAGI::Middleware::ErrorHandler->new->wrap($app);

#!/usr/bin/env perl
#   pagi-server --app examples/request/form.pl --port 5000
#   curl -d 'tag=perl&tag=pagi' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $form = await $req->form_params(max_fields => 2);
    my @tags = $form->get_all('tag');
    await PAGI::Response::JSON->new(content => {tags => \@tags})->call($scope, $receive, $send);
};

PAGI::Middleware::ErrorHandler->new->wrap($app);

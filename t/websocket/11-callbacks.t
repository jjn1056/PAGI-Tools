#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use Future;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope receive_from);

subtest 'each_message is the callback interface' => sub {
    ok !PAGI::WebSocket->can($_), "no $_" for qw(on_message on run);
};

subtest 'a message exception fails the loop directly' => sub {
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(scope => $scope, send => sub { Future->done },
        receive => receive_from($scope, {type => 'websocket.receive', text => 'hello'}));
    $ws->accept->get;
    is dies { $ws->each_message(sub { die "handler failed\n" })->get }, "handler failed\n";
};

done_testing;

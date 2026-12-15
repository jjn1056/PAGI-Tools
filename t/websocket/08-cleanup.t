#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Future;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope receive_from);

subtest 'an idle helper can be released while the transport remains live' => sub {
    require Scalar::Util;
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub {die}, send => sub {die});
    Scalar::Util::weaken(my $weak = $ws);
    undef $ws;
    ok !defined($weak);
    $scope->{'pagi.connection'}->_mark_complete;
};

subtest 'connection reports peer close to a synchronous end observer' => sub {
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(scope => $scope, send => sub { Future->done },
        receive => receive_from($scope, {type => 'websocket.disconnect', code => 1000, reason => 'Bye'}));
    $ws->accept->get;
    my @ends;
    $ws->connection->on_end(sub { push @ends, [@_, $ws->close_code, $ws->close_reason] });
    $ws->receive->get;
    $ws->receive->get;
    is \@ends, [[undef, undef, 1000, 'Bye']];
    ok $ws->is_closed;
};

done_testing;

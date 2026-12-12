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

subtest 'WebSocket GCd after close when callback captured object' => sub {
    use Scalar::Util qw(weaken);
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send    = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);

    my $weak;
    {
        my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
        weaken($weak = $ws);
        $ws->accept->get;

        # Callback captures $ws — would leak without clearing
        $ws->on_error(sub { my $x = $ws });
        $ws->receive->get;
        $ws->on_error(sub { my $x = $ws });  # late registration must not recreate the cycle
    }   # lexical $ws drops here

    is $weak, undef, 'WebSocket GCd after close cleared callback cycle';
};

done_testing;

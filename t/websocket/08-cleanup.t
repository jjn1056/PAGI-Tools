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

subtest 'async on_error callback is awaited' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'hello' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send    = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @fired;
    $ws->on_error(async sub { push @fired, 'async-error' });
    $ws->on_message(sub { die "message handler error\n" });

    is dies { $ws->run->get }, "message handler error\n",
        'run() re-raises the message error after on_error';
    is \@fired, ['async-error'], 'async on_error callback was awaited';
};

subtest 'with no on_error, a message callback error is re-raised, not warned' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => '{not json' },
    );
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(
        scope => $scope, receive => receive_from($scope, @events), send => sub { Future->done });
    $ws->accept->get;
    $ws->on_message(sub { die "bad json\n" });

    my @warnings;
    my $error = do {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        dies { $ws->run->get };
    };
    is $error, "bad json\n", 'run() re-raises the error for the server to report';
    is \@warnings, [], 'so nothing is also warned';
};

subtest 'async on_error exception does not prevent other callbacks' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'hello' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send    = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @fired;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };

    # async die produces a failed Future — only caught if _trigger_error awaits
    $ws->on_error(async sub { die "async error handler exploded\n" });
    $ws->on_error(sub { push @fired, 'second' });
    $ws->on_message(sub { die "message error\n" });

    is dies { $ws->run->get }, "message error\n",
        'run() re-raises the message error after on_error';
    is \@fired, ['second'], 'second on_error ran despite async first dying';
    ok scalar @warnings, 'async exception in on_error callback was warned';
    like $warnings[0], qr/async error handler exploded/, 'warning contains error text';
};

subtest 'callback arrays cleared after close (breaks cycles)' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send    = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    $ws->on_error(sub   { 1 });
    $ws->on_message(sub { 1 });

    $ws->receive->get;   # disconnect → fires + should clear callbacks

    is scalar @{$ws->{_on_error}},   0, '_on_error array cleared after close';
    is scalar @{$ws->{_on_message}}, 0, '_on_message array cleared after close';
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
        $ws->on_message(sub { my $x = $ws });

        $ws->receive->get;   # fires callbacks, clears array
    }   # lexical $ws drops here

    is $weak, undef, 'WebSocket GCd after close cleared callback cycle';
};

done_testing;

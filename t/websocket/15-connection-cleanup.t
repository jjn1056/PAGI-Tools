use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::WebSocket;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope receive_from send_to);

subtest 'plain application waits for unsubscribe on a handler error' => sub {
    my $scope = ws_scope();
    my $gate = Future->new;
    my @sent;
    my $ws = PAGI::WebSocket->new(scope => $scope, send => send_to($scope, \@sent),
        receive => receive_from($scope, {type => 'websocket.receive', text => 'hello'}));
    my @order;
    my $app = (async sub {
        await $ws->accept;
        my $ok = eval {
            await $ws->each_text(async sub { die "handler failed\n" });
            1;
        };
        my $error = $@;
        push @order, 'unsubscribe';
        await $gate;
        push @order, 'released';
        die $error unless $ok;
    })->();
    is \@order, ['unsubscribe'];
    ok $ws->is_connected, 'handler can clean up before server sees the failure';
    ok !$app->is_ready;
    $gate->done;
    is \@order, [qw(unsubscribe released)];
    is dies { $app->get }, "handler failed\n";
    $ws->connection->_mark_disconnected('server_error');
};

subtest 'concurrent closes share the underlying send across observer cancellation' => sub {
    my $scope = ws_scope();
    my $pending = Future->new;
    my @events;
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die }, send => sub {
        push @events, $_[0]{type};
        return $_[0]{type} eq 'websocket.close' ? $pending : Future->done;
    });
    $ws->accept->get;
    my $first = $ws->close;
    my $second = $ws->close;
    $first->cancel;
    ok !$pending->is_cancelled;
    is $ws->connection_state, 'closing';
    ok $ws->connection->is_connected;
    ok !$ws->is_connected;
    is \@events, [qw(websocket.accept websocket.close)];
    $pending->done;
    is $second->get, exact_ref($ws);
    $ws->connection->_mark_complete;
    ok $ws->connection->end_future->is_done;
};
done_testing;

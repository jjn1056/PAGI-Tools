use strict;
use warnings;
use Test2::V0;
use Future::AsyncAwait;

use PAGI::WebSocket;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope);

# Helper to create fresh scope for each test
sub make_scope {
    return ws_scope(path => '/test');
}

my @sent_messages;
my $send = sub {
    my ($msg) = @_;
    push @sent_messages, $msg;
    return Future->done;
};

my $receive = sub { Future->done({ type => 'websocket.connect' }) };

subtest 'keepalive method exists' => sub {
    my $ws = PAGI::WebSocket->new(scope => make_scope(), receive => $receive, send => $send);
    ok($ws->can('keepalive'), 'keepalive method exists');
};

subtest 'keepalive sends websocket.keepalive event' => sub {
    my $ws = PAGI::WebSocket->new(scope => make_scope(), receive => $receive, send => $send);
    $ws->accept->get;
    @sent_messages = ();

    $ws->keepalive(30)->get;

    is(scalar @sent_messages, 1, 'one message sent');
    is($sent_messages[0]{type}, 'websocket.keepalive', 'correct event type');
    is($sent_messages[0]{interval}, 30, 'correct interval');
    ok(!exists $sent_messages[0]{timeout}, 'no timeout when not specified');
};

subtest 'keepalive with timeout sends both interval and timeout' => sub {
    my $ws = PAGI::WebSocket->new(scope => make_scope(), receive => $receive, send => $send);
    $ws->accept->get;
    @sent_messages = ();

    $ws->keepalive(30, 20)->get;

    is(scalar @sent_messages, 1, 'one message sent');
    is($sent_messages[0]{type}, 'websocket.keepalive', 'correct event type');
    is($sent_messages[0]{interval}, 30, 'correct interval');
    is($sent_messages[0]{timeout}, 20, 'correct timeout');
};

subtest 'keepalive returns self for chaining' => sub {
    my $ws = PAGI::WebSocket->new(scope => make_scope(), receive => $receive, send => $send);
    $ws->accept->get;
    my $result = $ws->keepalive(25)->get;
    is(ref($result), ref($ws), 'returns same type');
    ok($result == $ws, 'returns $self for chaining');
};

subtest 'keepalive with 0 interval disables keepalive' => sub {
    my $ws = PAGI::WebSocket->new(scope => make_scope(), receive => $receive, send => $send);
    $ws->accept->get;
    @sent_messages = ();

    $ws->keepalive(0)->get;

    is(scalar @sent_messages, 1, 'message sent');
    is($sent_messages[0]{type}, 'websocket.keepalive', 'correct event type');
    is($sent_messages[0]{interval}, 0, 'interval is 0 to disable');
};

done_testing;

use strict;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::WebSocket;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope);

# try_send_* must honor its contract — returns false on a failed send, never
# throws — WITHOUT fabricating a 1006 "Connection lost" disconnect or marking a
# live socket closed. A real send error (encoding/validation/bug) is NOT a
# disconnect, so the connection state must be left untouched. This is
# distinct from a send after close: a send after the app's OWN close never
# reaches the transport (is_closed short-circuits it below); a send after the
# PEER already closed is a tolerated no-op per spec (dropped, not delivered,
# but does not raise) — neither of those is the failure this test exercises.

sub connected_ws_that_dies {
    my $scope = ws_scope(path => '/ws');
    my $ws = PAGI::WebSocket->new(
        scope => $scope, receive => sub { Future->done }, send => sub {
            die "real send error\n" if $_[0]{type} eq 'websocket.send';
            Future->done;
        });
    $ws->accept->get;
    return $ws;
}

for my $m (qw(try_send_text try_send_bytes try_send_json)) {
    subtest "$m: failure returns 0 and leaves connection state intact" => sub {
        my $ws = connected_ws_that_dies();
        my $arg = $m eq 'try_send_json' ? { a => 1 } : 'payload';

        my $ok = $ws->$m($arg)->get;

        is $ok, 0, "$m returns false on a failed send";
        ok !$ws->is_closed, 'a non-disconnect error does NOT mark the socket closed';
        is $ws->close_code, undef, 'no fabricated 1006 close code';
        is $ws->close_reason, undef, 'no fabricated close reason (state untouched)';
    };
}

subtest 'try_send on an already-closed socket still short-circuits to 0' => sub {
    my $scope = ws_scope(path => '/ws');
    my @sent;
    my $ws = PAGI::WebSocket->new(
        scope => $scope, receive => sub { Future->done }, send => sub { push @sent, $_[0]; Future->done });
    $ws->accept->get;
    @sent = ();

    # The peer closes and the server completes the connection.
    my $connection = $scope->{'pagi.connection'};
    $connection->_set_peer_close(1000, 'done');
    $connection->_mark_complete;

    is $ws->try_send_text('x')->get, 0, 'returns 0 when already closed';
    is \@sent, [], 'nothing reaches the transport';
};

# A failure is reported to on_error, as PAGI::SSE's try_send* report theirs,
# and the method still returns false without throwing.
subtest 'try_send_* failures reach on_error' => sub {
    for my $m (qw(try_send_text try_send_bytes try_send_json)) {
        my $ws = connected_ws_that_dies();
        my @errors;
        $ws->on_error(sub { push @errors, $_[0] });
        is($ws->$m($m eq 'try_send_json' ? { a => 1 } : 'x')->get, 0, "$m: a send error returns 0");
        is(scalar @errors, 1, "$m: and is reported once");
        like($errors[0], qr/real send error/, "$m: with the error itself");
    }

    my @errors;
    my $ws = PAGI::WebSocket->new(scope => ws_scope(path => '/ws'), receive => sub { Future->done }, send => sub { Future->done });
    $ws->accept->get;
    $ws->on_error(sub { push @errors, $_[0] });
    is($ws->try_send_text(bless {}, 'PAGITest::NotAString')->get, 0, 'a value that is not a string returns 0');
    like($errors[-1], qr/send_text requires a string or an object that overloads stringification/,
        'and the refusal is reported');
    {
        package PAGITest::DiesStringifying;
        use overload '""' => sub { die "stringify refused\n" };
    }
    is($ws->try_send_bytes(bless {}, 'PAGITest::DiesStringifying')->get, 0, 'an object whose "" dies returns 0');
    like($errors[-1], qr/\Astringify refused/, "and the object's own exception is reported");
};

done_testing;

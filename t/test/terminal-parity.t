use strict;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;

use PAGI::Test::Client;
use Test::Lib;
use PAGITest::LowercaseHeaders;

# PAGI::Test::Client records the disconnect detail PAGI::Server records for
# each terminal outcome (PAGI-Server's lib/PAGI/Server/Connection.pm, cited
# per case). A test-client behaviour change gets an UPGRADING entry.

# Runs $app under $protocol ('sse' or 'websocket'); returns the connection.
sub ended {
    my ($protocol, $app) = @_;
    my $c;
    my $client = PAGI::Test::Client->new(app => async sub {
        my ($scope, @channels) = @_;
        $c = $scope->{'pagi.connection'};
        await $app->(@channels);
    });
    eval { $client->$protocol('/'); 1 };
    return $c;
}

subtest 'an SSE app that dies after sse.start' => sub {
    # Connection.pm:7451, via _detail_from_error (:43-51): the first line,
    # without " at FILE line N".
    my $c = ended(sse => async sub {
        my ($receive, $send) = @_;
        await $send->({ type => 'sse.start' });
        die "the feed broke\nsecond line\n";
    });
    is($c->disconnect_reason, 'server_error', 'server_error');
    is($c->disconnect_detail, 'the feed broke', 'the first line');

    $c = ended(sse => async sub {
        my ($receive, $send) = @_;
        await $send->({ type => 'sse.start' });
        die 'the feed broke';
    });
    is($c->disconnect_detail, 'the feed broke', 'without the location Perl adds');
};

subtest 'an SSE app that dies before sse.start' => sub {
    # Connection.pm:1780-1781: _detail_from_error when the app failed.
    my $c = ended(sse => async sub { die "no feed today\n" });
    is($c->disconnect_detail, 'no feed today', 'the first line');
};

subtest 'an SSE app that returns without starting' => sub {
    # Connection.pm:7498 (and :1781): no response was started.
    my $c = ended(sse => async sub { return });
    is($c->disconnect_reason, 'server_error', 'server_error');
    is($c->disconnect_detail, 'no response was started', 'no response was started');
};

subtest 'an SSE app that returns after sse.start without sse.close' => sub {
    # Connection.pm:7451.
    my $c = ended(sse => async sub {
        my ($receive, $send) = @_;
        await $send->({ type => 'sse.start' });
    });
    is($c->disconnect_detail, 'sse.start without sse.close', 'sse.start without sse.close');
};

for my $protocol ('sse', 'websocket') {
    subtest "a $protocol refusal left unfinished" => sub {
        # Connection.pm:7475 (SSE) and :8197 (WebSocket).
        my $c = ended($protocol => async sub {
            my ($receive, $send) = @_;
            await $send->({ type => 'http.response.start', status => 403, headers => [] });
            await $send->({ type => 'http.response.body', body => 'no', more => 1 });
        });
        is($c->disconnect_reason, 'server_error', 'server_error');
        is($c->disconnect_detail, 'refusal started but never completed',
            'refusal started but never completed');
    };
}

for my $protocol ('sse', 'websocket') {
    subtest "a $protocol refusal the app dies in" => sub {
        # PAGI-Server Connection.pm, the refusal branches of the HTTP/1.1
        # tails and _h2_incomplete_scope_end (fix/failure-detail, W4).
        my $c = ended($protocol => async sub {
            my ($receive, $send) = @_;
            await $send->({ type => 'http.response.start', status => 403, headers => [] });
            await $send->({ type => 'http.response.body', body => 'no', more => 1 });
            die "the handler broke\nsecond line\n";
        });
        is($c->disconnect_reason, 'server_error', 'server_error');
        is($c->disconnect_detail, 'the handler broke', 'the first line');
    };
}

subtest 'a WebSocket app that dies after accept' => sub {
    # PAGI-Server Connection.pm, _handle_websocket_request: a failure after
    # accept ends with _detail_from_error (fix/failure-detail, W1).
    my $c = ended(websocket => async sub {
        my ($receive, $send) = @_;
        await $receive->();
        await $send->({ type => 'websocket.accept' });
        die "the handler broke\nsecond line\n";
    });
    is($c->disconnect_reason, 'server_error', 'server_error');
    is($c->disconnect_detail, 'the handler broke', 'the first line');
};

subtest 'a WebSocket app that dies before accepting' => sub {
    # The same tail before accept (W2).
    my $c = ended(websocket => async sub { my ($receive) = @_; await $receive->(); die "the handler broke\n" });
    is($c->disconnect_reason, 'server_error', 'server_error');
    is($c->disconnect_detail, 'the handler broke', 'the first line');
};

subtest 'a WebSocket app that returns without accepting or refusing' => sub {
    # Connection.pm:8216.
    my $c = ended(websocket => async sub {
        my ($receive, $send) = @_;
        await $receive->();
    });
    is($c->disconnect_reason, 'server_error', 'server_error');
    is($c->disconnect_detail, 'no response was started', 'no response was started');
};

subtest 'a WebSocket app that returns without a closing handshake' => sub {
    # Connection.pm:8261.
    my $c = ended(websocket => async sub {
        my ($receive, $send) = @_;
        await $receive->();
        await $send->({ type => 'websocket.accept' });
    });
    is($c->disconnect_reason, 'server_error', 'server_error');
    is($c->disconnect_detail, 'accepted socket left without a closing handshake',
        'accepted socket left without a closing handshake');
};

subtest 'is_closed is true once the stream is over; sent events stay readable' => sub {
    my $sse = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        await $send->({ type => 'sse.start' });
        await $send->({ type => 'sse.send', data => 'one' });
        await $send->({ type => 'sse.send', data => 'two' });
        await $send->({ type => 'sse.close' });
    })->sse('/');
    ok($sse->is_closed, 'SSE: closed when the application closed the stream');
    is([ map { $sse->receive_event->{data} } 1 .. 2 ], [ 'one', 'two' ], 'SSE: both events readable');

    my $returned = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        await $send->({ type => 'sse.start' });
        await $send->({ type => 'sse.send', data => 'last' });
    })->sse('/');
    ok($returned->is_closed, 'SSE: closed when the application returned without sse.close');
    is($returned->receive_event->{data}, 'last', 'SSE: its event still readable');

    my $ws = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        await $receive->();
        await $send->({ type => 'websocket.accept' });
        await $send->({ type => 'websocket.send', text => 'hello' });
        await $send->({ type => 'websocket.close', code => 1000 });
    })->websocket('/');
    ok($ws->is_closed, 'WebSocket: closed when the application closed it');
    is($ws->receive_text, 'hello', 'WebSocket: the message is readable');
};

for my $protocol (qw(sse websocket stream)) {
    subtest "$protocol can interrupt a read without losing a later failure" => sub {
        my ($app, $conn, $values, $held);
        my $read = Future->new;
        my $gate = Future->new;
        my $handler = async sub {
            my ($scope, $receive, $send) = @_;
            $conn = $scope->{'pagi.connection'};
            my $discard = $conn->cancel_on_end(sub { Future->new });
            $discard->cancel;
            my $opening = await $receive->();
            is $opening->{type}, $protocol eq 'stream' ? 'http.request'
                : $protocol eq 'sse' ? 'sse.request' : 'websocket.connect';
            $values = [await $conn->cancel_on_end(sub { Future->done(7, 'seven') })];
            await $send->($protocol eq 'stream' ? {type => 'http.response.start', status => 200, headers => []}
                : $protocol eq 'sse' ? {type => 'sse.start', status => 200} : {type => 'websocket.accept'});
            await $conn->cancel_on_end(sub { $read });
            $held = !$gate->is_ready && !$app->is_ready && !$conn->is_connected;
            await $gate;
        };
        my $client = PAGI::Test::Client->new(app => sub { $app = $handler->(@_) });
        my $peer = $client->$protocol('/');
        is $values, [7, 'seven'];
        if ($protocol eq 'stream') {
            # HTTP close drives the handler to its bounded deadline.
            require Future::IO;
            my $release = Future::IO->sleep(0)->on_done(sub { $gate->fail("late\n") });
            $peer->close;
            is $peer->response->exception, "late\n";
        } else {
            $peer->close;
            ok !$app->is_ready && !$gate->is_ready;
            $gate->fail("late\n");
            like dies { $peer->close }, qr/late/;
        }
        ok $held && $read->is_cancelled;
        is scalar $app->failure, "late\n";
    };
}
done_testing;

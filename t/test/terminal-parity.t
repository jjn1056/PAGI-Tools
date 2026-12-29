use strict;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use Future::IO;

use PAGI::Test::Client;
use Test::Lib;
use PAGITest::BrokenException ();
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

for my $protocol ('websocket', 'sse') {
    subtest "a broken diagnostic ends the $protocol stream" => sub {
        local $PAGI::Test::_Drive::TIMEOUT = 1;
        my $bad = Local::DatabaseError->new;
        my ($conn, $end);
        my $client = PAGI::Test::Client->new(app => async sub {
            my ($scope, $receive, $send) = @_;
            $conn = $scope->{'pagi.connection'};
            $end = $conn->end_future;
            if ($protocol eq 'websocket') {
                await $receive->();
                await $send->({type => 'websocket.accept'});
            } else {
                await $send->({type => 'sse.start'});
            }
            die $bad;
        });

        my $caught = dies { $client->$protocol('/') };
        is $caught, exact_ref($bad);
        is $conn->disconnect_reason, 'server_error';
        is $conn->disconnect_detail, '[unprintable Local::DatabaseError]';
        ok $end->is_done;
        is scalar($end->get), 'server_error' if $end->is_done;
        is $bad->{calls}, 1;
    };
}

subtest 'a throw after sse.close leaves a clean end intact' => sub {
    local $PAGI::Test::_Drive::TIMEOUT = 1;
    my $bad = Local::DatabaseError->new;
    my ($conn, $end);
    my $client = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        $conn = $scope->{'pagi.connection'};
        $end = $conn->end_future;
        await $send->({type => 'sse.start'});
        await $send->({type => 'sse.close'});
        die $bad;
    });

    my $caught = dies { $client->sse('/') };
    is $caught, exact_ref($bad);
    is $conn->disconnect_reason, undef;
    is $conn->disconnect_detail, undef;
    ok $end->is_done;
    is scalar($end->get), undef if $end->is_done;
    is $bad->{calls}, 0;
};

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
        my ($app, $conn, $held);
        my $read = Future->new;
        my $gate = Future->new;
        my $handler = async sub {
            my ($scope, $receive, $send) = @_;
            $conn = $scope->{'pagi.connection'};
            my $discard = $conn->end_future;
            $discard->cancel;
            my $opening = await $receive->();
            is $opening->{type}, $protocol eq 'stream' ? 'http.request'
                : $protocol eq 'sse' ? 'sse.request' : 'websocket.connect';
            await $send->($protocol eq 'stream' ? {type => 'http.response.start', status => 200, headers => []}
                : $protocol eq 'sse' ? {type => 'sse.start', status => 200} : {type => 'websocket.accept'});
            $conn->on_end(sub { $read->done(undef) });
            await $read;
            $held = !$gate->is_ready && !$app->is_ready && !$conn->is_connected;
            await $gate;
        };
        my $client = PAGI::Test::Client->new(app => sub { $app = $handler->(@_) });
        my $peer = $client->$protocol('/');
        if ($protocol eq 'stream') {
            # HTTP close drives the handler to its bounded deadline.
            my $release = Future::IO->sleep(0)->on_done(sub { $gate->fail("late\n") });
            $peer->close;
            is $peer->response->exception, "late\n";
        } else {
            local $PAGI::Test::_Drive::TIMEOUT = 0; # the test holds the gate
            $peer->close;
            ok !$app->is_ready && !$gate->is_ready;
            $gate->fail("late\n");
            like dies { $peer->close }, qr/late/;
        }
        ok $held && $read->is_done;
        is scalar $app->failure, "late\n";
    };
}

for my $method (qw(get stream sse)) {
    my $type = $method eq 'sse' ? 'sse' : 'http';
    for my $end (qw(complete abort)) {
        subtest "$method $end settles pending and later reads" => sub {
            my ($body, $cancelled, $callback, @reads);
            my $client = PAGI::Test::Client->new(app => async sub {
                my ($scope, $receive, $send) = @_;
                await $send->($type eq 'sse' ? {type => 'sse.start'}
                    : {type => 'http.response.start', status => 200, headers => []});
                $body = $receive->();
                @reads = map { $receive->() } 1 .. 2;
                $receive->()->on_ready(sub { $callback = shift });
                $cancelled = $receive->();
                $cancelled->cancel;
                if ($end eq 'abort') {
                    $scope->{'pagi.connection'}->abort('stop');
                } else {
                    await $send->($type eq 'sse' ? {type => 'sse.close'}
                        : {type => 'http.response.body', body => 'ok'});
                }
                push @reads, $receive->(), $receive->();
            });
            $client->$method('/', body => 'bytes', $method eq 'sse' ? (method => 'POST') : ());
            is $body->result, {type => "$type.request", body => 'bytes', more => 0},
                'already delivered final body survives';
            ok $cancelled->is_cancelled, 'only the cancelled read is cancelled';
            is scalar @reads, 4;
            ok $callback, 'a receive held only by the channel reaches its callback';
            push @reads, $callback if $callback;
            for my $read (@reads) {
                if ($end eq 'abort') {
                    ok $read->is_failed, 'aborted read failed' or next;
                    is [($read->failure)[1,2]], ['pagi.disconnected', 'app_abort'];
                } else {
                    ok $read->is_done, 'clean read completed' or next;
                    is $read->result, {type => "$type.disconnect"};
                }
            }
        };

        subtest "$method $end before first receive cannot deliver buffered input" => sub {
            my @reads;
            my $client = PAGI::Test::Client->new(app => async sub {
                my ($scope, $receive, $send) = @_;
                if ($end eq 'abort') {
                    $scope->{'pagi.connection'}->abort;
                } else {
                    await $send->({type => 'http.response.start', status => 403, headers => []});
                    await $send->({type => 'http.response.body', body => 'no'});
                }
                @reads = ($receive->(), $receive->());
            });
            my $error = dies { $client->$method('/', body => 'bytes', $method eq 'sse' ? (method => 'POST') : ()) };
            if ($type eq 'sse' && $end eq 'abort') {
                like $error, qr/SSE connection not started/, 'aborted before starting SSE';
            } else {
                is $error, undef;
            }
            is scalar @reads, 2;
            for my $read (@reads) {
                if ($end eq 'abort') {
                    ok $read->is_failed, 'aborted before the first read' or next;
                    is [($read->failure)[1,2]], ['pagi.disconnected', 'app_abort'];
                } else {
                    ok $read->is_done, 'clean response ends input' or next;
                    is $read->result, {type => "$type.disconnect"};
                }
            }
        };
    }
}

for my $method (qw(get stream)) {
    subtest "$method rethrows an independent categorized error after abort" => sub {
        my $client = PAGI::Test::Client->new(raise_app_exceptions => 1, app => async sub {
            my ($scope) = @_;
            $scope->{'pagi.connection'}->abort;
            await Future->fail("same text\n", 'audit.failed', 'client_closed', 'extra');
        });
        my $error = dies { $client->$method('/') };
        isa_ok $error, ['Future::Exception'];
        is [$error->category, $error->details], ['audit.failed', 'client_closed', 'extra'] if ref $error;
    };
}

for my $method (qw(stream sse websocket)) {
    subtest "$method treats only a matching departure as ordinary" => sub {
        for my $case (
            ['pagi.disconnected', 'client_closed', 1],
            ['pagi.disconnected', 'app_abort', 0],
            ['audit.failed', 'client_closed', 0],
        ) {
            my ($category, $reason, $quiet) = @$case;
            my $client = PAGI::Test::Client->new(raise_app_exceptions => 1, app => async sub {
                my ($scope, $receive, $send) = @_;
                await $receive->();
                await $send->($method eq 'sse' ? {type => 'sse.start'}
                    : $method eq 'stream' ? {type => 'http.response.start', status => 200, headers => []}
                    : {type => 'websocket.accept'});
                await $scope->{'pagi.connection'}->end_future;
                await Future->fail("same text\n", $category, $reason, 'extra');
            });
            my $peer = $client->$method('/');
            $peer->simulate_abnormal_close if $method eq 'websocket';
            my $error = dies { $peer->close };
            if ($quiet) {
                is $error, undef;
            } else {
                isa_ok $error, ['Future::Exception'];
                is [$error->category, $error->details], [$category, $reason, 'extra'] if ref $error;
            }
        }
    };
}

subtest 'a buffered request delivers end observers after an asynchronous send' => sub {
    local $PAGI::Test::_Drive::TIMEOUT = 0.2;
    my @order;
    my $client = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        my $conn = $scope->{'pagi.connection'};
        my $end = $conn->end_future;
        $conn->on_complete(sub { push @order, 'complete' });
        $conn->on_end(sub { push @order, 'end' });
        await Future::IO->sleep(0.001);
        await $send->({type => 'http.response.start', status => 200, headers => []});
        await $send->({type => 'http.response.body', body => 'ok'});
        push @order, 'sent';
        await $end;
        push @order, 'resumed';
    });
    is dies { $client->get('/') }, undef;
    is \@order, [qw(sent complete end resumed)];
};

for my $end (qw(complete abort)) {
    subtest "stream close drives cleanup after $end" => sub {
        for my $raise (0, 1) {
            my $stream = PAGI::Test::Client->new(raise_app_exceptions => $raise, app => async sub {
                my ($scope, $receive, $send) = @_;
                if ($end eq 'abort') {
                    $scope->{'pagi.connection'}->abort('bye');
                } else {
                    await $send->({type => 'http.response.start', status => 200, headers => []});
                    await $send->({type => 'http.response.body', body => 'ok'});
                }
                await Future::IO->sleep(0.001);
                die "cleanup failed\n";
            })->stream('/');
            ok $stream->is_closed;
            is dies { $stream->close }, $raise ? "cleanup failed\n" : undef;
            is $stream->response->exception, "cleanup failed\n";
            is $stream->response->status, $end eq 'complete' ? 200 : undef;
            is $stream->response->disconnect_reason, $end eq 'abort' ? 'app_abort' : undef;
        }
    };
}

for my $method (qw(sse websocket)) {
    subtest "$method raises delayed cleanup failures when the test ends the session" => sub {
        my $client = PAGI::Test::Client->new(app => async sub {
            my ($scope, $receive, $send) = @_;
            await $receive->();
            await $send->({type => $method eq 'sse' ? 'sse.start' : 'websocket.accept'});
            await $scope->{'pagi.connection'}->end_future;
            await Future::IO->sleep(0.001);
            die "cleanup failed\n";
        });
        my $peer = $client->$method('/');
        is dies { $peer->close }, "cleanup failed\n";
        is dies { $peer->close }, undef, 'only once';
        is dies { $client->$method('/', sub {}) }, "cleanup failed\n", 'callback form';
        if ($method eq 'websocket') {
            my $manual = $client->websocket('/', close_mode => 'manual');
            $manual->close;
            ok !$manual->is_closed;
            is dies { $manual->complete_close }, "cleanup failed\n";
        }
    };
}

done_testing;

use v5.24;
use warnings;
use Test2::V0;
$SIG{ALRM} = sub { die "session test timed out\n" };
alarm 30;
use Future;
use Future::AsyncAwait;
use Future::Interest;
use PAGI::App::Endpoint::WebSocket;
use PAGI::Response::Text;
use PAGI::Response::Stream;
use PAGI::App::URLMap;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope receive_from send_to);

package Local::Socket {
    use parent 'PAGI::App::Endpoint::WebSocket';
    use Class::Tiny qw(connect receive disconnect);
    async sub on_connect {
        my ($self, $ws) = @_;
        if ($self->connect) { await $self->connect->($ws) }
        else                { await $self->SUPER::on_connect($ws) }
    }
    async sub on_disconnect {
        my ($self, $ws, $code) = @_;
        await $self->disconnect->($ws, $code) if $self->disconnect;
    }
}

package Local::Reader {
    use parent -norequire, 'Local::Socket';
    async sub on_receive {
        my ($self, $ws, $message) = @_;
        await $self->receive->($ws, $message);
    }
}

package Local::Bytes {
    use parent -norequire, 'Local::Reader';
    sub encoding { 'bytes' }
}

package Local::JSON {
    use parent -norequire, 'Local::Reader';
    sub encoding { 'json' }
}

like dies { Local::Socket->to_app }, qr/instance/;
my $unused = sub { die "unexpected channel use\n" };
subtest 'an HTTP request to a WebSocket mount fails before on_connect' => sub {
    my ($connects, $reads, $writes) = (0, 0, 0);
    my $ep = Local::Socket->new(connect => async sub { ++$connects });
    my $app = PAGI::App::URLMap->new->mount('/chat' => $ep)->to_app;
    my $scope = {type => 'http', method => 'GET', path => '/chat',
        'pagi.connection' => PAGI::Test::ConnectionState->new};
    like dies { $app->($scope, sub { ++$reads }, sub { ++$writes })->get },
        qr/requires scope type 'websocket', got 'http'/;
    is [$connects, $reads, $writes], [0, 0, 0];
};

subtest 'typed readers await each message before dispatching the next' => sub {
    for my $case (
        ['Local::Reader', 'send_text', "\x{2603}", 'later'],
        ['Local::Bytes',  'send_bytes', "\x00\xff", ''],
        ['Local::JSON',   'send_json', {count => 2}, undef],
    ) {
        my ($class, $send, $first, $second) = @$case;
        my @seen;
        my $gate = Future->new;
        my $endpoint = $class->new(receive => async sub {
            push @seen, $_[1];
            await $gate;
        });
        my $peer = PAGI::Test::Client->new(app => $endpoint->to_app)->websocket('/');
        $peer->$send($first);
        $peer->$send($second);
        is \@seen, [$first], "$class is busy with the first message";
        $gate->done;
        $peer->pump;
        is \@seen, [$first, $second], "$class delivers decoded payloads in order";
        $peer->close;
    }
};

subtest 'a shared passive endpoint keeps each visit until its own disconnect' => sub {
    my (%active, @ended);
    my $endpoint = Local::Socket->new(
        connect => async sub {
            my ($ws) = @_;
            await $ws->accept;
            $active{$ws->path} = $ws;
        },
        disconnect => async sub {
            my ($ws, $code) = @_;
            is delete($active{$ws->path}), exact_ref($ws);
            push @ended, [$ws->path, $code, $ws->close_reason];
        },
    );
    my $client = PAGI::Test::Client->new(app => $endpoint->to_app);
    my $first = $client->websocket('/first');
    my $second = $client->websocket('/second');
    is [sort keys %active], [qw(/first /second)];
    $second->close(1008, 'policy');
    is [keys %active], ['/first'];
    $first->simulate_abnormal_close;
    is \@ended, [['/second', 1008, 'policy'], ['/first', 1006, undef]];
    is \%active, {};
};

subtest 'disconnect lets the current hook finish before cleanup' => sub {
    for my $hook (qw(connect receive)) {
        my $blocked = Future->new;
        my $cleanup = Future->new;
        my @codes;
        my $endpoint = Local::Reader->new(
            $hook => async sub {
                my ($ws) = @_;
                await $ws->accept if $hook eq 'connect';
                await $blocked;
                return;
            },
            disconnect => async sub {
                push @codes, $_[1];
                await $cleanup;
            },
        );
        my $app = $endpoint->to_app;
        my $call;
        my $client = PAGI::Test::Client->new(app => sub { $call = $app->(@_) });
        my $peer = $client->websocket('/');
        $peer->send_text('work') if $hook eq 'receive';
        local $PAGI::Test::_Drive::TIMEOUT = 0; # only this test can release $blocked
        $peer->close(1001, 'leaving');
        is \@codes, [], "$hook still owns its work";
        $blocked->done unless $blocked->is_ready;
        is \@codes, [1001];
        ok !$call->is_ready, 'disconnect hook can still work';
        $cleanup->done;
        ok $call->is_done;
    }
};

subtest 'no session to release before accept succeeds' => sub {
    for my $mode (qw(unanswered denied failed_hook failed_send)) {
        my (@sent, @codes);
        my $scope = ws_scope();
        my $endpoint = Local::Reader->new(
            connect => async sub {
                my ($ws) = @_;
                if ($mode eq 'denied') {
                    await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'refused'));
                } elsif ($mode eq 'failed_hook') {
                    die "admission failed\n";
                } elsif ($mode eq 'failed_send') {
                    await $ws->accept;
                }
            },
            disconnect => async sub { push @codes, $_[1] },
        );
        my $send = $mode eq 'failed_send' ? sub { Future->fail("upgrade failed\n") } : send_to($scope, \@sent);
        my $call = $endpoint->to_app->($scope, $unused, $send);
        if ($mode eq 'failed_hook') { is dies { $call->get }, "admission failed\n" }
        elsif ($mode eq 'failed_send') { is dies { $call->get }, "upgrade failed\n" }
        else { ok $call->is_done }
        is \@codes, [], "$mode has no disconnect hook";
        is [map { $_->{type} } @sent], $mode eq 'denied' ? [qw(http.response.start http.response.body)] : [];
    }
};

subtest 'a connect hook can stop waiting for shared authentication on disconnect' => sub {
    my $auth = Future->new;
    my $scope = ws_scope();
    my @codes;
    my $app = Local::Socket->new(
        connect => async sub {
            my ($ws) = @_;
            my $interest = Future::Interest->new(until => $ws->connection->end_future);
            my $admitted = await $interest->observe($auth);
            await $ws->accept if $admitted && !$ws->is_closed;
        },
        disconnect => async sub { push @codes, $_[1] },
    )->to_app;
    my $call = $app->($scope, $unused, $unused);
    $scope->{'pagi.connection'}->_mark_disconnected('read_error');
    ok !$auth->is_ready, "upstream work remains owned";
    $auth->done("late");
    ok $call->is_done;
    is \@codes, [];
};

package Local::CancellableConnect {
    use parent -norequire, 'Local::Socket';
    sub on_connect {
        my $self = shift;
        return $self->{admission} = $self->SUPER::on_connect(@_);
    }
}

subtest 'independently cancelled admission fails while the peer is open' => sub {
    for my $accepted (0, 1) {
        my $blocked = Future->new;
        my $scope = ws_scope();
        my (@sent, @codes);
        my $endpoint = Local::CancellableConnect->new(
            connect => async sub {
                await $_[0]->accept if $accepted;
                await $blocked;
            },
            disconnect => async sub { push @codes, $_[1] },
        );
        my $call = $endpoint->to_app->($scope, $unused, send_to($scope, \@sent));
        $endpoint->{admission}->cancel;
        like dies { $call->get }, qr/cancelled/;
        is \@codes, $accepted ? [1011] : [];
    }
};

subtest 'terminal delivery can precede settlement of the accept send' => sub {
    for my $admitted (0, 1) {
        my $scope = ws_scope();
        my $conn = $scope->{'pagi.connection'};
        my $handshake = Future->new;
        my $cleanup = Future->new;
        my @codes;
        my $endpoint = Local::Socket->new(disconnect => async sub {
            push @codes, $_[1];
            await $cleanup;
        });
        my $call = $endpoint->to_app->($scope, $unused, sub {
            $conn->_mark_response_started if $admitted;
            return $handshake;
        });
        $conn->_mark_disconnected('read_error');
        ok !$call->is_ready, 'awaits the actual handshake result';
        if ($admitted) {
            $handshake->done;
            is \@codes, [1006], 'a successfully admitted session runs its hook';
            ok !$call->is_ready;
            $cleanup->done;
            ok $call->is_done;
        } else {
            my @lost = ("lost\n", 'pagi.disconnected', 'read_error', 'upgrade');
            $handshake->fail(@lost);
            is \@codes, [], 'a failed send established no session';
            is [$call->failure], \@lost;
        }
    }
};

subtest 'an in-flight handshake delivers its failed send to on_connect' => sub {
    my $scope = ws_scope();
    my $gate = Future->new;
    my @codes;
    my $app = Local::Socket->new(
        connect => async sub {
            my ($ws) = @_;
            eval { await $ws->accept; 1 } or die "connect hook saw: $@";
        },
        disconnect => async sub { push @codes, $_[1] },
    )->to_app;
    my $call = $app->($scope, $unused, sub { $gate });
    $scope->{'pagi.connection'}->_mark_disconnected('read_error');
    $gate->fail("upgrade failed\n");
    is dies { $call->get }, "connect hook saw: upgrade failed\n";
    is \@codes, [];
};

package Local::AbortedRefusal {
    use Class::Tiny qw(cleanup);
    sub to_app {
        my ($self) = @_;
        return async sub {
            my ($scope) = @_;
            $scope->{'pagi.connection'}->abort('cannot send the refusal');
            await $self->cleanup;
            die "refusal task failed\n";
        };
    }
}

subtest 'refusal can end the scope before returning its cleanup Future' => sub {
    my $scope = ws_scope();
    my ($auth, $cleanup) = (Future->new, Future->new);
    my $endpoint = Local::Socket->new(connect => async sub {
        my ($ws) = @_;
        await $auth;
        await $ws->deny(Local::AbortedRefusal->new(cleanup => $cleanup));
    });
    my $call = $endpoint->call($scope, $unused, $unused);
    $auth->done;
    ok !$scope->{'pagi.connection'}->is_connected;
    ok !$cleanup->is_ready;
    ok !$call->is_ready, 'scope end did not cancel the refusal';
    $cleanup->done unless $cleanup->is_ready;
    is scalar $call->failure, "refusal task failed\n";
};

for my $action (qw(deny accept close)) {
    subtest "$action aborts and fails before returning to on_connect" => sub {
        my $scope = ws_scope();
        my $auth = Future->new;
        my @warnings;
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my $endpoint = Local::Socket->new(connect => async sub {
            my ($ws) = @_;
            await $auth;
            if ($action eq 'deny') {
                await $ws->deny(Local::AbortedRefusal->new(cleanup => Future->done));
            } else {
                await $ws->accept;
                await $ws->close if $action eq 'close';
            }
        });
        my $call = $endpoint->call($scope, $unused, sub {
            return Future->done if $_[0]{type} ne "websocket.$action";
            $scope->{'pagi.connection'}->abort('send aborted');
            die "send failed\n";
        });
        $auth->done;
        ok PAGI::Test::_Drive::drive($call, 1);
        is scalar $call->failure, $action eq 'deny' ? "refusal task failed\n" : "send failed\n";
        is \@warnings, [];
    };
}

package Local::RefusalBody {
    use Class::Tiny qw(gate outcomes);
    async sub produce {
        my ($self, $writer) = @_;
        await $writer->write('no admission');
    }
    async sub close {
        my ($self, $outcome) = @_;
        push @{$self->outcomes}, $outcome;
        await $self->gate;
    }
}

subtest 'a refused handshake awaits the response producer and resumes its hook' => sub {
    for my $throw_after_deny (0, 1) {
        my $gate = Future->new;
        my (@outcomes, @codes, @warnings);
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my $refusal = PAGI::Response::Stream->new(status => 403,
            body => Local::RefusalBody->new(gate => $gate, outcomes => \@outcomes));
        my $app = Local::Socket->new(
            connect => async sub {
                await $_[0]->deny($refusal);
                die "after refusal\n" if $throw_after_deny;
            },
            disconnect => async sub { push @codes, $_[1] },
        )->to_app;
        my $call;
        my $client = PAGI::Test::Client->new(app => sub { $call = $app->(@_) });
        my $peer = $client->websocket('/');
        ok $peer->refused;
        is $peer->response->status, 403;
        is \@outcomes, ['finished'];
        ok !$gate->is_ready, 'response completion leaves cleanup running';
        ok !$call->is_ready, 'endpoint still owns the refusal response';
        $gate->done unless $gate->is_ready;
        if ($throw_after_deny) { is dies { $call->get }, "after refusal\n" }
        else { ok $call->is_done }
        is \@codes, [];
        is \@warnings, [], 'the refusal coroutine completed normally';
    }
};

subtest 'local close in either hook returns while peer close metadata is absent' => sub {
    for my $hook (qw(connect receive)) {
        my $scope = ws_scope();
        my (@sent, @ended);
        my $endpoint = Local::Reader->new(
            $hook => async sub {
                my ($ws) = @_;
                await $ws->accept if $hook eq 'connect';
                await $ws->close(1008, 'local policy');
            },
            disconnect => async sub {
                my ($ws, $code) = @_;
                push @ended, [$code, $ws->close_code];
            },
        );
        my $receive = receive_from($scope, {type => 'websocket.receive', text => 'close'});
        my $send = sub { push @sent, $_[0]{type}; Future->done };
        my $call = $endpoint->to_app->($scope, $receive, $send);
        ok $call->is_done;
        is \@sent, [qw(websocket.accept websocket.close)];
        is \@ended, [[1000, undef]];
    }
};

subtest 'handler failure reaches an open peer after the disconnect hook settles' => sub {
    for my $hook (qw(connect receive)) {
        for my $cleanup_fails (0, 1) {
            my (@codes, @warnings, @sent);
            my $gate = Future->new;
            my $endpoint = Local::Reader->new(
                $hook => async sub {
                    my ($ws) = @_;
                    await $ws->accept if $hook eq 'connect';
                    die "handler failed\n";
                },
                disconnect => async sub {
                    push @codes, $_[1];
                    await $gate;
                },
            );
            my $scope = ws_scope();
            my $receive = receive_from($scope, {type => 'websocket.receive', text => 'fail'});
            local $SIG{__WARN__} = sub { push @warnings, @_ };
            my $call = $endpoint->to_app->($scope, $receive, send_to($scope, \@sent));
            is \@codes, [1011];
            ok !$call->is_ready, 'application still owns cleanup';
            ok $scope->{'pagi.connection'}->is_connected, 'peer is still open';
            $cleanup_fails ? $gate->fail("cleanup failed\n") : $gate->done;
            is dies { $call->get }, "handler failed\n";
            is scalar(@warnings), $cleanup_fails;
            like $warnings[0], qr/cleanup failed/ if $cleanup_fails;
            is [map { $_->{type} } @sent], ['websocket.accept'], 'application never started shutdown';
            is \@codes, [1011], 'one hook invocation';
        }
    }
};

subtest 'a standalone cleanup failure propagates' => sub {
    my $endpoint = Local::Socket->new(disconnect => async sub { die "unsubscribe failed\n" });
    my $peer = PAGI::Test::Client->new(app => $endpoint->to_app)->websocket('/');
    is dies { $peer->close }, "unsubscribe failed\n";
};

for my $case (qw(receive before_write during_write cleanup_error audit_error wrong_reason)) {
    subtest "accepted socket ends during $case" => sub {
        my $scope = ws_scope();
        my $conn = $scope->{'pagi.connection'};
        my ($write, $cleanup) = (Future->new, Future->new);
        my (@sent, @hooks, @warnings);
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my $ep = Local::Reader->new(
            receive => async sub {
                my ($ws, $text) = @_;
                $conn->_mark_disconnected('client_closed') if $case eq 'before_write';
                await $ws->send_text($text);
            },
            disconnect => async sub {
                my ($ws, $code) = @_;
                push @hooks, [$code, $ws->close_code, $ws->close_reason];
                await $cleanup;
            },
        );
        my $input = $case eq 'receive'
            ? {type => 'websocket.disconnect', code => 1006, reason => 'client_closed'}
            : {type => 'websocket.receive', text => 'hello'};
        my $app = $ep->to_app->($scope, receive_from($scope, $input), sub {
            push @sent, $_[0]{type};
            return $write unless $_[0]{type} eq 'websocket.accept';
            $conn->_mark_response_started;
            return Future->done;
        });
        my @failure = ("lost peer\n", 'pagi.disconnected', 'client_closed', 'trace');
        $failure[1] = 'audit' if $case eq 'audit_error';
        $failure[2] = 'app_abort' if $case eq 'wrong_reason';
        if ($case ne 'receive') {
            $conn->_mark_disconnected('client_closed') if $conn->is_connected;
            is \@hooks, [], 'send settles before cleanup';
            $write->fail(@failure);
        }
        my $code = $case eq 'audit_error' || $case eq 'wrong_reason' ? 1011 : 1006;
        is \@hooks, [[$code, 1006, undef]], 'only handler faults use 1011';
        ok !$app->is_ready, 'dispatch awaits the hook';
        if ($case eq 'cleanup_error') {
            @failure = ("audit storage failed\n", 'storage', 'session');
            $cleanup->fail(@failure);
        } else {
            $cleanup->done;
        }
        if ($case eq 'receive') {
            ok $app->is_done, 'receive consumed the disconnect event';
            is \@sent, ['websocket.accept'];
        } else {
            is [$app->failure], \@failure;
            is \@sent, [qw(websocket.accept websocket.send)], 'no second close';
        }
        is scalar @hooks, 1;
        is \@warnings, [];
    };
}

subtest 'a handler fault preserves peer Close metadata' => sub {
    my $scope = ws_scope();
    my $blocked = Future->new;
    my @ended;
    my $ep = Local::Reader->new(
        receive => sub { $blocked },
        disconnect => async sub {
            my ($ws, $code) = @_;
            push @ended, [$code, $ws->close_code, $ws->close_reason];
        },
    );
    my $read = receive_from($scope, {type => 'websocket.receive', text => 'work'});
    my $app = $ep->to_app->($scope, $read, send_to($scope, []));
    $scope->{'pagi.connection'}->_set_peer_close(1001, 'server_error');
    $scope->{'pagi.connection'}->_mark_complete;
    $blocked->fail("client_closed\n", 'audit');
    is [$app->failure], ["client_closed\n", 'audit'];
    is \@ended, [[1011, 1001, 'server_error']];
};

alarm 0;
done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Response;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);

{
    package Local::Feed;
    use parent 'PAGI::SSE';
    sub prepare {
        my ($self, $args) = @_;
        $self->SUPER::prepare($args);
        $self->{job} = $self->path_param('job');
    }
}

sub feed {
    my ($scope, $send) = @_;
    return Local::Feed->new(scope => $scope, receive => sub { die 'unexpected read' },
        send => $send // sub { Future->done });
}

like dies { feed(sse_scope(type => 'websocket')) },
    qr/requires scope type 'sse', got 'websocket'/, 'reject a WebSocket before starting the feed';

for my $case ([[], undef], [['0'], '0'], [[''], ''], [[qw(a b)], undef]) {
    my $sse = feed(sse_scope(method => 'POST', path_params => {job => 'reports'},
        headers => [map { ['last-event-id', $_] } @{$case->[0]}]));
    is $sse->last_event_id, $case->[1];
    is $sse->method, 'POST';
    is $sse->{job}, 'reports';
    is $sse->connection_state, 'pending';
}

subtest 'start accepts a header object with repeated names' => sub {
    my @wire;
    my $sse = feed(sse_scope(), sub { push @wire, $_[0]; Future->done });
    my $headers = PAGI::Headers->new([['X-Tag', 'a'], ['X-Tag', 'b']]);
    $sse->start(headers => $headers)->get;
    is $wire[0]{headers}, [['x-tag', 'a'], ['x-tag', 'b']];
};

subtest 'start distinguishes omitted, empty and nested headers' => sub {
    for my $input (undef, [], [['X-Tag', '0']]) {
        my @sent;
        my $sse = feed(sse_scope(), sub { push @sent, $_[0]; Future->done });
        if (defined $input) {
            $sse->start(headers => $input)->get;
            is $sent[0]{headers}, $input;
        } else {
            $sse->start->get;
            ok !exists $sent[0]{headers};
        }
    }
};

subtest 'failed header conversion leaves the handshake unanswered' => sub {
    { package Local::BadHeader; use overload '""' => sub { die "cannot stringify\n" } }
    my @sent;
    my $sse = feed(sse_scope(), sub { push @sent, $_[0]; Future->done });
    for my $bad (['x'], [['x']]) {
        like dies { $sse->start(headers => $bad)->get },
            qr/name\/value pairs at \Q${\ __FILE__}\E line/;
    }
    like dies { $sse->start(headers => ['x' => bless({}, 'Local::BadHeader')])->get },
        qr/cannot stringify/;
    is \@sent, [];
};

my $response = PAGI::Response->new(status => 204);
subtest 'handshake in progress' => sub {
    my $scope = sse_scope();
    my $gate = Future->new;
    my @wire;
    my $sse = feed($scope, sub { push @wire, $_[0]; $gate });
    ok !$sse->can('receive'), 'no public setter for the receive callback';
    like dies { $sse->close->get }, qr/start/i;
    my $start = $sse->start(headers => ['x-job' => 'demo']);
    ok !$sse->is_connected && !$sse->is_closed, 'awaiting start';
    ok $sse->send_text('early')->is_failed, 'wait for start before writing events';
    $sse->connection->_mark_disconnected('client_closed');
    my @lost = ("lost\n", 'pagi.disconnected', 'client_closed', 'trace');
    $gate->fail(@lost);
    is [$start->failure], \@lost;
    ok !$sse->_was_accepted;
    ok $sse->is_closed;
    ok !$sse->is_started;
    is \@wire, [{type => 'sse.start', status => 200, headers => [['x-job','demo']]}];
};

subtest 'failed start leaves an unanswered request available for refusal' => sub {
    my $scope = sse_scope();
    my $c = $scope->{'pagi.connection'};
    my @wire;
    my $sse = feed($scope, sub {
        my ($event) = @_;
        push @wire, $event->{type};
        return Future->fail('start failed') if $event->{type} eq 'sse.start';
        $c->_mark_response_started if $event->{type} eq 'http.response.start';
        $c->_mark_complete if $event->{type} eq 'http.response.body';
        return Future->done;
    });
    ok $sse->start->is_failed;
    $sse->decline($response)->get;
    $sse->close->get;
    ok $sse->decline($response)->is_failed;
    is \@wire, [qw(sse.start http.response.start http.response.body)];
};

package Local::PendingDecline {
    sub to_app { my ($self) = @_; return sub { $self->{work} } }
}

subtest 'cancelling decline cancels the HTTP app and releases the unanswered request' => sub {
    my $sse = feed(sse_scope());
    my $work = Future->new;
    my $decline = $sse->decline(bless {work => $work}, 'Local::PendingDecline');
    $decline->cancel;
    ok $work->is_cancelled;
    $sse->start->get;
    ok $sse->is_started;
};

subtest 'concurrent close callers await a single ordered send' => sub {
    my $scope = sse_scope();
    my $wire_close = Future->new;
    my (@wire, @callbacks);
    my $sse = feed($scope, sub {
        push @wire, $_[0];
        $scope->{'pagi.connection'}->_mark_response_started if $_[0]{type} eq 'sse.start';
        return $_[0]{type} eq 'sse.close' ? $wire_close : Future->done;
    });
    $sse->connection->on_end(sub { push @callbacks, [@_] });
    $sse->start->get;
    ok $sse->decline($response)->is_failed;
    ok $sse->is_connected && !$sse->is_closed;
    my $first = $sse->close(reason => 'job_complete');
    my $second = $sse->close;
    is $sse->connection_state, 'closing';
    ok !$sse->is_connected && !$sse->is_closed, 'closing on a live scope';
    ok !$second->is_ready;
    ok $sse->send_text('late')->is_failed, 'cannot send after local close';
    $first->cancel;
    ok !$wire_close->is_cancelled;
    $sse->connection->_mark_complete;
    ok $sse->is_closed && !$sse->is_connected;
    ok !$second->is_ready;
    $wire_close->done;
    ok $first->is_cancelled && $second->is_done;
    is \@callbacks, [[undef, undef]];
    is $wire[-1], {type => 'sse.close', reason => 'job_complete'};
    is scalar @wire, 2;
};
my @lost = ("subscriber left\n", 'pagi.disconnected', 'client_closed', 'trace');

for my $answer (qw(start decline)) {
    subtest "authorization finishes after a drop, then $answer" => sub {
        my ($auth, $late) = (Future->new, Future->new);
        my @sent;
        my $sse = feed(sse_scope(), sub { push @sent, $_[0]{type}; $late });
        my $work = (async sub {
            my $ok = await $auth;
            return $ok ? await $sse->start : await $sse->decline($response);
        })->();
        $sse->connection->_mark_disconnected('client_closed');
        $auth->done($answer eq 'start');
        ok !$work->is_ready, 'await the attempted answer';
        $late->fail(@lost) unless $work->is_ready;
        is \@sent, [$answer eq 'start' ? 'sse.start' : 'http.response.start'];
        is [$work->failure], \@lost;
        ok !$sse->_was_accepted;
    };
}

subtest 'a successful start survives a delayed audit and a later loss' => sub {
    my $gate = Future->new;
    my $sse = feed(sse_scope(), sub { $gate });
    my $opening = $sse->start;
    $sse->connection->_mark_response_started;
    $sse->connection->_mark_disconnected('client_closed');
    ok !$opening->is_ready, 'middleware still working';
    $gate->done;
    ok $opening->is_done && $sse->_was_accepted && $sse->is_closed;
};

subtest 'an interrupted initial keepalive still leaves a session to release' => sub {
    my $gate = Future->new;
    my @sent;
    my $sse = PAGI::SSE->new(scope => sse_scope(), keepalive_interval => 5,
        receive => sub { die }, send => sub {
            push @sent, $_[0]{type};
            return $_[0]{type} eq 'sse.start' ? Future->done : $gate;
        });
    my $opening = $sse->start;
    ok $sse->_was_accepted && !$opening->is_ready;
    $sse->connection->_mark_disconnected('client_closed');
    $gate->fail(@lost);
    is [$opening->failure], \@lost;
    ok $sse->_was_accepted && $sse->is_closed;
    is \@sent, [qw(sse.start sse.keepalive)];
};

{
    package Local::ObservedFeed;
    use parent 'PAGI::SSE';
    sub prepare {
        my ($self, $args) = @_;
        my ($send, $events) = @$args{qw(send events)};
        $args->{send} = sub { push @$events, $_[0]{type}; return $send->(@_) };
        $self->SUPER::prepare($args);
    }
}

subtest 'a subclass wraps every send before SUPER::prepare' => sub {
    my @events;
    my $sse = Local::ObservedFeed->new(scope => sse_scope(), events => \@events,
        keepalive_interval => 10, receive => sub { die }, send => sub { Future->done });
    $sse->start->get;
    $sse->send_text('ready')->get;
    $sse->close->get;
    is \@events, [qw(sse.start sse.keepalive sse.send sse.close)];
};

{
    package Local::OtherAnswer;
    sub to_app { ++$_[0]{conversions}; return sub { Future->done } }
}

subtest 'an answered handshake never runs another refusal app' => sub {
    my $sent = 0;
    my $sse = feed(sse_scope(), sub { ++$sent; Future->done });
    $sse->connection->_mark_response_started;
    my $refusal = bless {conversions => 0}, 'Local::OtherAnswer';
    ok $sse->decline($refusal)->is_failed;
    is $refusal->{conversions}, 0, 'did not construct the app';
    ok $sse->start->is_failed;
    is $sent, 0, 'no second handshake reached the sender';
    ok !$sse->_was_accepted;
};

subtest 'a clean close by another sender prevents further events' => sub {
    my @events;
    my $sse = feed(sse_scope(), sub { push @events, $_[0]{type}; Future->done });
    $sse->start->get;
    $sse->connection->_mark_complete;
    ok $sse->send_text('late')->is_failed;
    is \@events, ['sse.start'];
};

done_testing;

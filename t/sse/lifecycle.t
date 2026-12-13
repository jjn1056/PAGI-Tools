use v5.24;
use warnings;
use Test2::V0;
use Future;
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
    ok !$sse->can('on_close') && !$sse->can('finished'), 'caller owns terminal work';
    ok !$sse->can('receive'), 'no public setter for the receive callback';
    ok !$sse->can('on'), 'use on_error directly';
    like dies { $sse->close->get }, qr/start/i;
    my $start = $sse->start(headers => ['x-job' => 'demo']);
    ok !$sse->is_connected && !$sse->is_closed, 'awaiting start';
    ok $sse->start->is_failed;
    ok $sse->decline($response)->is_failed;
    $sse->connection->_mark_disconnected('client_closed');
    $gate->done;
    ok $start->is_done;
    ok $sse->is_closed;
    ok !$sse->is_started;
    is \@wire, [{type => 'sse.start', status => 200, headers => [['x-job','demo']]}];
};

subtest 'cancelling the only start observer leaves the stream able to send' => sub {
    my $scope = sse_scope();
    my $gate = Future->new;
    my @wire;
    my $sse = feed($scope, sub {
        push @wire, $_[0]{type};
        return $_[0]{type} eq 'sse.start' ? $gate : Future->done;
    });
    my $start = $sse->start;
    $start->cancel;
    undef $start;
    ok !$gate->is_cancelled;
    ok !$sse->is_started;
    $sse->connection->_mark_response_started;
    $gate->done;
    ok $sse->is_started;
    $sse->send('ready')->get;
    is \@wire, [qw(sse.start sse.send)];
    $sse->connection->_mark_complete;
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
done_testing;

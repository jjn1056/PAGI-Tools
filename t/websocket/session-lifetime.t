use v5.24;
use warnings;
use Test2::V0;
$SIG{ALRM} = sub { die "session test timed out\n" };
alarm 30;
use Future;
use Future::AsyncAwait;
use Future::Interest;
use PAGI::WebSocket;
use PAGI::Test::_Drive ();
use lib 't/lib';
use PAGITest::Connected qw(ws_scope send_to receive_from);

subtest 'the loop awaits a data send through middleware after peer close' => sub {
    my $scope = ws_scope();
    my $send = send_to($scope, []);
    my $audit = Future->new;
    my $ws = PAGI::WebSocket->new(scope => $scope,
        receive => receive_from($scope, {type => 'websocket.receive', text => 'hello'}),
        send => async sub {
            my ($event) = @_;
            await $send->($event);
            await $audit if $event->{type} eq 'websocket.send';
        });
    $ws->accept->get;
    my $loop = $ws->each_text(async sub { await $ws->send_text($_[0]) });
    $ws->connection->_set_peer_close(1000, '');
    $ws->connection->_mark_complete;
    ok !$loop->is_ready, 'middleware is still working';
    $audit->fail("audit failed\n") unless $audit->is_ready;
    is scalar $loop->failure, "audit failed\n";
};

subtest 'a handler can leave a shared lookup when the client leaves' => sub {
    my $scope = ws_scope();
    my $lookup = Future->new;
    my @sent;
    my $ws = PAGI::WebSocket->new(scope => $scope, send => send_to($scope, \@sent),
        receive => receive_from($scope, {type => 'websocket.receive', text => 'sku'}));
    $ws->accept->get;
    my $finished;
    my $loop = $ws->each_text(async sub {
        my $interest = Future::Interest->new(until => $ws->connection->end_future);
        my $product = await $interest->observe($lookup);
        await $ws->send_json($product) if $ws->is_connected && defined $product;
        ++$finished;
    });
    $ws->connection->_mark_disconnected('client_closed');
    ok !$lookup->is_ready, "upstream work remains owned";
    $lookup->done("late");
    ok $finished, 'the handler resumes without cancelling the lookup';
    ok $loop->is_done;
};

subtest 'a failed close handled by the callback stays handled' => sub {
    my $scope = ws_scope();
    my $send = send_to($scope, []);
    my $ws = PAGI::WebSocket->new(scope => $scope,
        receive => receive_from($scope, {type => 'websocket.receive', text => 'bye'}),
        send => sub { $_[0]{type} eq 'websocket.close' ? Future->fail("close failed\n") : $send->(@_) });
    $ws->accept->get;
    my $caught;
    my $loop = $ws->each_text(async sub {
        eval { await $ws->close };
        $caught = $@;
    });
    is $caught, "close failed\n";
    ok $loop->is_done;
};

subtest 'independent cancellation fails the live loop' => sub {
    my $scope = ws_scope();
    my @sent;
    my $ws = PAGI::WebSocket->new(scope => $scope, send => send_to($scope, \@sent),
        receive => sub { Future->done({type => 'websocket.receive', text => 'pending'}) });
    $ws->accept->get;
    my $work = Future->new;
    my $loop = $ws->each_text(sub { $work });
    $work->cancel;
    ok $loop->is_failed;
    ok $ws->is_connected;
    $ws->close->get;
};

subtest 'already-ended scope skips receive and callback' => sub {
    my $scope = ws_scope();
    $scope->{'pagi.connection'}->_mark_complete;
    my $ws = PAGI::WebSocket->new(scope => $scope, send => sub {die}, receive => sub {die});
    my $loop = $ws->each_text(sub { die 'unexpected callback' });
    ok PAGI::Test::_Drive::drive($loop, 1);
    ok $loop->is_done;
};

sub frame {
    my ($method, $word) = @_;
    return { type => 'websocket.receive', bytes => $word } if $method eq 'each_bytes';
    return { type => 'websocket.receive', text => $method eq 'each_json' ? qq("$word") : $word };
}

for my $method (qw(each_text each_bytes each_message each_json)) {
    subtest "$method accepts plain callbacks and waits for a returned Future" => sub {
        my @queue = map { frame($method, $_) } qw(one two three);
        my $reads = 0;
        my $ws = PAGI::WebSocket->new(scope => ws_scope(), send => sub { Future->done },
            receive => sub { ++$reads; Future->done(shift @queue) });
        $ws->accept->get;
        my $gate = Future->new;
        my @seen;
        my $loop = $ws->$method(sub {
            my ($value) = @_;
            $value = $value->{text} if $method eq 'each_message';
            return $gate if push(@seen, $value) == 1;
            return scalar @seen;
        });
        is $reads, 1, 'no read ahead while callback is pending';
        $gate->done;
        ok $loop->is_done, 'ordinary return values finish dispatch';
        is \@seen, [qw(one two three)];
    };
}

for my $method (qw(each_text each_bytes each_message each_json)) {
    subtest "$method finishes logout with update still queued" => sub {
        my @queue = map { frame($method, $_) } qw(logout update);
        my $ws = PAGI::WebSocket->new(scope => ws_scope(), send => sub { Future->done },
            receive => sub { @queue ? Future->done(shift @queue) : Future->new });
        $ws->accept->get;
        my @seen;
        my $callback = sub {
            my ($value) = @_;
            $value = $value->{text} if $method eq 'each_message';
            push @seen, $value;
            return $ws->close(1000, 'Logged out') if $value eq 'logout';
            return;
        };
        my $loop = $ws->$method($callback);
        is \@seen, ['logout'], 'only logout delivered';
        is \@queue, [frame($method, 'update')], 'update was never read';
        ok $loop->is_done, 'iteration finished before acknowledgement';
        ok $ws->connection->is_connected, 'transport is live';
    };
}

for my $case ([each_text => {text => 'update'}], [each_bytes => {text => 'ignored'}],
              [each_json => {text => '{'}], [each_message => {type => 'websocket.connect'}]) {
    my ($method, $fields) = @$case;
    subtest "$method checks local close after a pending read" => sub {
        my $read = Future->new;
        my ($reads, $calls) = (0, 0);
        my $ws = PAGI::WebSocket->new(scope => ws_scope(), send => sub { Future->done },
            receive => sub { ++$reads == 1 ? $read : Future->new });
        my @opts = $method eq 'each_json' ? (on_invalid_json => sub { ++$calls }) : ();
        ok $ws->$method(sub {}, @opts)->is_failed, 'live socket requires accept';
        $ws->accept->get;
        my $loop = $ws->$method(sub { ++$calls }, @opts);
        $ws->close->get;
        $read->done({type => 'websocket.receive', %$fields});
        ok $loop->is_done;
        ok $ws->$method(sub { ++$calls }, @opts)->is_done, 'closing socket skips reads';
        is $calls, 0;
        is $reads, 1;
    };
}

subtest 'each_json propagates a failed callback Future' => sub {
    my @queue = (frame('each_json', 'hello'));
    my $ws = PAGI::WebSocket->new(scope => ws_scope(), send => sub { Future->done },
        receive => sub { Future->done(shift @queue) });
    $ws->accept->get;
    my @invalid;
    my $loop = $ws->each_json(sub { Future->fail("write failed\n") },
        on_invalid_json => sub { push @invalid, $_[0] });
    ok $loop->is_failed;
    is scalar $loop->failure, "write failed\n" if $loop->is_failed;
    is \@invalid, [];
};

alarm 0;
done_testing;

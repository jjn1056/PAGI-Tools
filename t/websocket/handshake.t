use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Headers;
use PAGI::Test::Client;
use PAGI::WebSocket;
use PAGI::Response::Text;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope send_to);

subtest 'start producers only after accept completes' => sub {
    my $scope = ws_scope();
    my $gate = Future->new;
    my @sent;
    my $send = send_to($scope, \@sent);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die 'unexpected read' },
        send => sub { $send->(@_); $_[0]{type} eq 'websocket.accept' ? $gate : Future->done });
    my $accept = $ws->accept;
    ok !$ws->is_closed && !$ws->is_connected, 'awaiting acceptance';
    like dies { $ws->send_text('early')->get }, qr/accept/i;
    like dies { $ws->receive->get }, qr/accept/i;
    like dies { $ws->keepalive(10)->get }, qr/accept/i;
    like dies { $ws->close->get }, qr/accept/i;
    is [map { $_->{type} } @sent], ['websocket.accept'];
    $gate->done;
    $accept->get;
    $ws->send_text('reply')->get;
    is $sent[1]{text}, 'reply';
    $ws->close->get;
};

for my $started (0, 1) {
    subtest "failed accept with response_started=$started" => sub {
        my $scope = ws_scope();
        my @sent;
        my $send = send_to($scope, \@sent);
        my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die 'unexpected read' },
            send => sub {
                if ($_[0]{type} eq 'websocket.accept') {
                    $scope->{'pagi.connection'}->_mark_response_started if $started;
                    die "upgrade failed\n" unless $started;
                    return Future->fail("upgrade failed\n");
                }
                return $send->(@_);
            });
        is dies { $ws->accept->get }, "upgrade failed\n";
        ok !$ws->is_connected;
        like dies { $ws->send_text('hello')->get }, qr/accept/i;
        if ($started) {
            like dies { $ws->deny(PAGI::Response::Text->new(content => 'no'))->get }, qr/response started/;
            is \@sent, [], 'no second response or WebSocket close';
        } else {
            $ws->deny(PAGI::Response::Text->new(status => 403, content => 'no'))->get;
            is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
            is $sent[0]{status}, 403;
        }
        ok !$ws->_was_accepted, 'failed handshake created no session';
    };
}

{
    package Local::OtherAnswer;
    sub to_app { ++$_[0]{conversions}; return sub { Future->done } }
}

subtest 'an answered handshake never runs another refusal app' => sub {
    my $sent = 0;
    my $ws = PAGI::WebSocket->new(scope => ws_scope(), receive => sub { die },
        send => sub { ++$sent; Future->done });
    $ws->connection->_mark_response_started;
    my $refusal = bless {conversions => 0}, 'Local::OtherAnswer';
    ok $ws->deny($refusal)->is_failed;
    is $refusal->{conversions}, 0, 'did not construct the app';
    like dies { $ws->accept->get }, qr/unanswered request/;
    is $sent, 0, 'no second handshake reached the sender';
    ok !$ws->_was_accepted;
};

subtest 'a refusal waits for its HTTP response to finish' => sub {
    my $scope = ws_scope();
    my $gate = Future->new;
    my @sent;
    my $send = send_to($scope, \@sent);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die }, send => async sub {
        my ($event) = @_;
        await $send->($event);
        await $gate if $event->{type} eq 'http.response.start';
    });
    my $response = PAGI::Response::Text->new(status => 403, content => 'no');
    my $denial = $ws->deny($response);
    ok !$denial->is_ready;
    ok $ws->accept->is_failed, 'the server has already started the HTTP answer';
    is [map { $_->{type} } @sent], ['http.response.start'];
    $gate->done;
    $denial->get;
    is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
    ok !$ws->is_connected;
};

sub helper_with_send {
    my ($reply) = @_;
    my $scope = ws_scope(path => '/ws');
    my $connection = $scope->{'pagi.connection'};
    my @sent;
    my $send = sub {
        my ($event) = @_;
        push @sent, $event;
        my $result = $reply ? $reply->($event) : Future->done;
        $connection->_mark_response_started
            if $event->{type} =~ /^(?:websocket\.accept|http\.response\.start)$/;
        return $result;
    };
    return (PAGI::WebSocket->new(scope => $scope, receive => sub { Future->new }, send => $send), \@sent);
}

my @lost = ("socket lost\n", 'pagi.disconnected', 'client_closed', 'trace');

for my $when (qw(before during after)) {
    subtest "peer leaves $when the bare accept" => sub {
        my $gate = Future->new;
        my $ws = PAGI::WebSocket->new(scope => ws_scope(), receive => sub { die }, send => sub { $gate });
        $ws->connection->_mark_disconnected('client_closed') if $when eq 'before';
        my $opening = $ws->accept;
        $ws->connection->_mark_response_started if $when eq 'after';
        $ws->connection->_mark_disconnected('client_closed') unless $when eq 'before';
        ok !$opening->is_ready, 'wait for the wrapped send';
        if ($when eq 'after') {
            $gate->done;
            ok $opening->is_done && $ws->_was_accepted, 'a delayed audit preserves the accepted session';
        } else {
            $gate->fail(@lost) unless $opening->is_ready;
            is [$opening->failure], \@lost;
            ok !$ws->_was_accepted, 'interrupted handshake created no session';
        }
        ok $ws->is_closed;
    };
}

subtest 'authorization finishes after a drop' => sub {
    my ($auth, $late) = (Future->new, Future->new);
    my @sent;
    my $ws = PAGI::WebSocket->new(scope => ws_scope(), receive => sub { die },
        send => sub { push @sent, $_[0]{type}; $late });
    my $work = (async sub {
        return if await $auth;
        await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'No'));
    })->();
    $ws->connection->_mark_disconnected('client_closed');
    $auth->done(0);
    ok !$work->is_ready, 'await the refusal send';
    $late->fail(@lost) unless $work->is_ready;
    is \@sent, ['http.response.start'];
    is [$work->failure], \@lost;
    ok !$ws->_was_accepted;
};

for my $when (qw(before during)) {
    subtest "drop $when a data send" => sub {
        my $gate = Future->new;
        my ($ws, $sent) = helper_with_send(sub { $_[0]{type} eq 'websocket.send' ? $gate : Future->done });
        $ws->accept->get;
        $ws->connection->_mark_disconnected('client_closed') if $when eq 'before';
        my $write = $ws->send_text('hello');
        $ws->connection->_mark_disconnected('client_closed') if $when eq 'during';
        ok !$write->is_ready, 'the send owns the failure';
        $gate->fail(@lost) unless $write->is_ready;
        is [$write->failure], \@lost;
        is [map { $_->{type} } @$sent], [qw(websocket.accept websocket.send)];
        ok $ws->_was_accepted && !$ws->is_connected;
    };
}

subtest 'a clean peer Close prevents another write' => sub {
    my ($ws, $sent) = helper_with_send();
    $ws->accept->get;
    $ws->connection->_set_peer_close(1001, 'going away');
    $ws->connection->_mark_complete;
    like dies { $ws->send_text('late')->get }, qr/closed/i;
    is [map { $_->{type} } @$sent], ['websocket.accept'];
    is [$ws->close_code, $ws->close_reason], [1001, 'going away'];
};

subtest 'two close callers after accept share one close' => sub {
    my $close_gate = Future->new;
    my ($ws, $sent) = helper_with_send(sub {
        return $_[0]{type} eq 'websocket.accept' ? Future->done : $close_gate;
    });
    $ws->accept->get;
    ok $ws->is_connected && !$ws->is_closed;
    my $one = $ws->close;
    my $two = $ws->close;
    $one->cancel;
    ok !$close_gate->is_ready && !$two->is_ready, 'other waiter still owns the close';
    ok $ws->send_text('late')->is_failed, 'no data after a local close';
    ok !$ws->is_connected && !$ws->is_closed, 'closing on a live scope';
    $close_gate->done;
    ok $two->is_done;
    is [map { $_->{type} } @$sent], [qw(websocket.accept websocket.close)];
    $ws->connection->_mark_complete;
    ok $ws->is_closed && !$ws->is_connected;
};

{
    package Local::Header;
    use overload '""' => sub { 'one' };
}

subtest 'accept copies ordered pairs and stringifies values' => sub {
    my ($ws, $sent) = helper_with_send();
    my $pairs = [['x-tag', bless({}, 'Local::Header')], ['x-tag', "\xff"]];
    $ws->accept(headers => $pairs)->get;
    $pairs->[1][1] = 'changed';
    is $sent->[0]{headers}, [['x-tag', 'one'], ['x-tag', "\xff"]];
};

subtest 'accept distinguishes omitted, empty, flat and snapshot headers' => sub {
    my ($plain, $wire) = helper_with_send();
    $plain->accept->get;
    ok !exists $wire->[0]{headers};
    my $pairs = [['x-tag', '0']];
    for my $case ([[], []], [['x-tag' => '0'], $pairs], [PAGI::Headers->new($pairs), $pairs]) {
        my ($input, $expected) = @$case;
        my ($ws, $sent) = helper_with_send();
        $ws->accept(headers => $input)->get;
        is $sent->[0]{headers}, $expected;
    }
};

subtest 'malformed header lists fail before calling send' => sub {
    my ($ws, $sent) = helper_with_send();
    for my $bad (['x-tag'], [['x-tag', 'a', 'b']]) {
        like dies { $ws->accept(headers => $bad)->get },
            qr/name\/value pairs at \Q${\ __FILE__}\E line/;
    }
    is $sent, [];
};

subtest 'the sender validates header names and bytes' => sub {
    for my $case (['bad name', 'ok', qr/RFC 9110 token/], ['x-tag', "\x{100}", qr/encode it to bytes/]) {
        my ($name, $value, $problem) = @$case;
        my $error;
        my $client = PAGI::Test::Client->new(app => async sub {
            my ($scope, $receive, $send) = @_;
            my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
            eval { await $ws->accept(headers => [$name, $value]) };
            $error = $@;
            await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'no'));
        });
        ok $client->websocket('/')->refused;
        like $error, $problem;
    }
};

done_testing;

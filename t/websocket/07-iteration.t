#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use Future;
use JSON::MaybeXS;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope receive_from);

subtest 'each_message iterates until disconnect' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'msg1' },
        { type => 'websocket.receive', text => 'msg2' },
        { type => 'websocket.receive', text => 'msg3' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @received;
    $ws->each_message(async sub {
        my ($event) = @_;
        push @received, $event->{text};
    })->get;

    is(\@received, ['msg1', 'msg2', 'msg3'], 'received all messages');
    ok($ws->is_closed, 'connection closed after iteration');
};

subtest 'each_text iterates text frames' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', bytes => "\x00" },  # skipped
        { type => 'websocket.receive', text => 'hello' },
        { type => 'websocket.receive', text => 'world' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @received;
    $ws->each_text(async sub {
        my ($text) = @_;
        push @received, $text;
    })->get;

    is(\@received, ['hello', 'world'], 'received text messages only');
};

subtest 'each_bytes iterates binary frames' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'ignored' },
        { type => 'websocket.receive', bytes => "\x00\x01" },
        { type => 'websocket.receive', bytes => "\xff" },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(
        scope => $scope,
        receive => receive_from($scope, @events),
        send => sub { Future->done });
    $ws->accept->get;

    my @received;
    $ws->each_bytes(async sub { push @received, $_[0] })->get;

    is(\@received, ["\x00\x01", "\xff"],
        'each_bytes yields binary frames and skips text frames');
};

subtest 'each_json iterates and decodes' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => '{"n":1}' },
        { type => 'websocket.receive', text => '{"n":2}' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @received;
    $ws->each_json(async sub {
        my ($data) = @_;
        push @received, $data->{n};
    })->get;

    is(\@received, [1, 2], 'received and decoded JSON');
};

subtest 'callback can send responses' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'ping' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my @sent;
    my $send = sub { push @sent, $_[0]; Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;
    @sent = ();

    $ws->each_text(async sub {
        my ($text) = @_;
        await $ws->send_text("pong: $text");
    })->get;

    is($sent[0]{text}, 'pong: ping', 'callback sent response');
};

subtest 'exception in callback propagates' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'trigger' },
    );
    my $send = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    like(
        dies {
            $ws->each_text(async sub {
                die "Intentional error";
            })->get;
        },
        qr/Intentional error/,
        'exception propagates'
    );
};

for my $case (
    [each_message => {text => 'message'}], [each_text => {text => 'text'}],
    [each_bytes => {bytes => "\x00"}], [each_json => {text => '{}'}],
) {
    my ($method, $payload) = @$case;
    subtest "$method propagates a handler error while the connection is live" => sub {
        my $scope = ws_scope();
        my $ws = PAGI::WebSocket->new(scope => $scope, send => sub { Future->done },
            receive => receive_from($scope, {type => 'websocket.receive', %$payload}));
        $ws->accept->get;
        is dies { $ws->$method(async sub { die "handler failed\n" })->get }, "handler failed\n";
        ok $ws->is_connected;
        $ws->connection->_mark_disconnected('server_error');
    };
}

subtest 'each_text delivers "0" and "" and runs until disconnect' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', text => 'a' },
        { type => 'websocket.receive', text => '0' },
        { type => 'websocket.receive', text => '' },
        { type => 'websocket.receive', text => 'b' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @received;
    $ws->each_text(async sub {
        my ($text) = @_;
        push @received, $text;
    })->get;

    is(\@received, ['a', '0', '', 'b'], 'every text frame delivered');
    ok($ws->is_closed, 'iteration ended at the disconnect');
};

subtest 'each_bytes delivers "0" and "" and runs until disconnect' => sub {
    my @events = (
        { type => 'websocket.connect' },
        { type => 'websocket.receive', bytes => 'a' },
        { type => 'websocket.receive', bytes => '0' },
        { type => 'websocket.receive', bytes => '' },
        { type => 'websocket.receive', bytes => 'b' },
        { type => 'websocket.disconnect', code => 1000 },
    );
    my $send = sub { Future->done };
    my $scope   = ws_scope();
    my $receive = receive_from($scope, @events);
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    $ws->accept->get;

    my @received;
    $ws->each_bytes(async sub {
        my ($bytes) = @_;
        push @received, $bytes;
    })->get;

    is(\@received, ['a', '0', '', 'b'], 'every binary frame delivered');
    ok($ws->is_closed, 'iteration ended at the disconnect');
};

{
    package Local::SigningOut;
    use parent 'PAGI::WebSocket';
    sub is_connected { !$_[0]{signed_out} && $_[0]->SUPER::is_connected }
}

subtest 'a subclass can stop iteration on logout and still close' => sub {
    my ($reads, @sent);
    my $ws = Local::SigningOut->new(scope => ws_scope(),
        receive => sub {
            die 'read after logout' if ++$reads > 1;
            return Future->done({type => 'websocket.receive', text => 'logout'});
        },
        send => sub { push @sent, $_[0]{type}; Future->done });
    $ws->accept->get;
    $ws->each_text(sub { $ws->{signed_out} = 1 if $_[0] eq 'logout'; return })->get;
    is $reads, 1, 'logout prevented another receive';
    ok $ws->close->is_done, 'a live accepted socket can still close';
    is \@sent, [qw(websocket.accept websocket.close)];
};

done_testing;

use strict;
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
    like dies { $ws->close_or_deny->get }, qr/accept/i;
    is $ws->try_send_bytes('early')->get, 0;
    is [map { $_->{type} } @sent], ['websocket.accept'];
    $gate->done;
    $accept->get;
    $ws->send_text('reply')->get;
    is $ws->try_send_text('broadcast')->get, 1;
    is [map { $_->{text} } @sent[1,2]], ['reply', 'broadcast'];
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
        is $ws->try_send_json({})->get, 0;
        like dies { $ws->accept->get }, qr/accept/i;
        if ($started) {
            like dies { $ws->deny(PAGI::Response::Text->new(content => 'no'))->get }, qr/response started/;
            $ws->close_or_deny->get;
            is \@sent, [], 'no second response or WebSocket close';
        } else {
            $ws->close_or_deny->get;
            is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
            is $sent[0]{status}, 403;
        }
        ok !$ws->_was_accepted, 'failed handshake created no session';
    };
}

subtest 'a response started elsewhere cannot become admission by this helper' => sub {
    my $scope = ws_scope();
    my $sent = 0;
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die },
        send => sub { ++$sent; Future->done });
    $ws->connection->_mark_response_started;
    like dies { $ws->accept->get }, qr/unanswered request/;
    is $sent, 0;
    ok !$ws->_was_accepted;
};

subtest 'refusal can be in middleware before response_started' => sub {
    my $scope = ws_scope();
    my $gate = Future->new;
    my @sent;
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die 'unexpected read' },
        send => sub { push @sent, $_[0]{type}; $gate });
    my $response = PAGI::Response::Text->new(status => 403, content => 'no');
    my $denial = $ws->deny($response);
    like dies { $ws->accept->get }, qr/refus/i;
    like dies { $ws->deny($response)->get }, qr/refus/i;
    is $ws->try_send_text('early')->get, 0;
    $ws->close_or_deny->get;
    is \@sent, ['http.response.start'];
    $gate->done;
    $denial->get;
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

subtest 'a cancelled accept observer cannot abandon the handshake' => sub {
    my $gate = Future->new;
    my ($ws) = helper_with_send(sub { $_[0]{type} eq 'websocket.accept' ? $gate : Future->done });
    my $observer = $ws->accept;
    $observer->cancel;
    ok !$gate->is_cancelled;
    undef $observer;
    ok !$ws->_was_accepted, 'still awaiting handshake outcome';
    $gate->done;
    ok $ws->is_connected, 'the server accepted the socket';
    ok $ws->_was_accepted;
    $ws->connection->_mark_complete;
    ok $ws->_was_accepted, 'admission survives terminal end';
    require Scalar::Util;
    Scalar::Util::weaken(my $weak = $ws);
    undef $ws;
    ok !defined($weak), 'the ended helper can be released';
};

for my $admitted (0, 1) {
    subtest "accept settles after scope end with admission=$admitted" => sub {
        my $scope = ws_scope();
        my $gate = Future->new;
        my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub { die },
            send => sub { $gate });
        my $accept = $ws->accept;
        $ws->connection->_mark_response_started if $admitted;
        $ws->connection->_mark_disconnected('client_closed');
        $gate->done;
        ok $accept->is_done, 'server can resolve a discarded send';
        ok $ws->is_closed;
        is !!$ws->_was_accepted, !!$admitted, 'only an admitted handshake created a session';
    };
}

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
            await $ws->close_or_deny;
        });
        ok $client->websocket('/')->refused;
        like $error, $problem;
    }
};

done_testing;

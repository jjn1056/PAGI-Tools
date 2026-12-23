#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope receive_from send_to);

subtest 'constructor accepts scope, receive, send' => sub {
    my $scope = ws_scope(
        path         => '/ws',
        query_string => 'token=abc',
        headers      => [
            ['host', 'example.com'],
            ['sec-websocket-protocol', 'chat, echo'],
        ],
        subprotocols => ['chat', 'echo'],
        client       => ['127.0.0.1', 54321],
    );
    my $receive = sub { };
    my $send = sub { };

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);

    ok($ws, 'constructor returns object');
    isa_ok($ws, 'PAGI::WebSocket');

    is($ws->connection_state, 'connecting', 'initial state is connecting');
    is($ws->close_code, undef, 'close_code starts undefined');
    is($ws->close_reason, undef, 'close_reason starts undefined');
    ref_is $ws->scope, $scope;
};

subtest 'dies on non-websocket scope type' => sub {
    my $scope = { type => 'http', headers => [] };
    my $receive = sub { };
    my $send = sub { };

    like(
        dies { PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send) },
        qr/requires scope type 'websocket', got 'http'/,
        'names both the expected and actual protocol'
    );
};

{
    package Local::Socket;
    use parent 'PAGI::WebSocket';

    sub prepare {
        my ($self, $args) = @_;
        my ($receive, $send, $events) = @$args{qw(receive send events)};
        $args->{receive} = sub { push @$events, 'read'; return $receive->() };
        $args->{send} = sub { push @$events, $_[0]{type}; return $send->(@_) };
        $self->SUPER::prepare($args);
    }
}

subtest 'a subclass can wrap both channels before SUPER::prepare' => sub {
    my $scope = ws_scope();
    my @events;
    my $ws = Local::Socket->new({
        scope => $scope, events => \@events, send => send_to($scope, []),
        receive => receive_from($scope, {type => 'websocket.receive', text => 'hello'}),
    });
    $ws->accept->get;
    is $ws->receive_text->get, 'hello';
    $ws->close->get;
    is \@events, [qw(websocket.accept read websocket.close)];
    ok !$ws->can('send'), 'no public setter for the send callback';
};

subtest 'scope property accessors' => sub {
    my $scope = ws_scope(
        path         => '/chat/room1',
        raw_path     => '/chat/room1',
        query_string => 'token=abc&user=bob',
        scheme       => 'wss',
        http_version => '1.1',
        headers      => [
            ['host', 'example.com'],
            ['origin', 'https://example.com'],
        ],
        subprotocols => ['chat', 'json'],
        client       => ['192.168.1.1', 54321],
        server       => ['example.com', 443],
    );
    my $receive = sub { };
    my $send = sub { };

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);

    is($ws->path, '/chat/room1', 'path accessor');
    is($ws->raw_path, '/chat/room1', 'raw_path accessor');
    is($ws->query_string, 'token=abc&user=bob', 'query_string accessor');
    is($ws->scheme, 'wss', 'scheme accessor');
    is($ws->http_version, '1.1', 'http_version accessor');
    is($ws->subprotocols, ['chat', 'json'], 'subprotocols accessor');
    is($ws->client, ['192.168.1.1', 54321], 'client accessor');
    is($ws->server, ['example.com', 443], 'server accessor');
    ok($ws->scope == $scope, 'scope returns raw scope');
};

subtest 'defaults for optional scope keys' => sub {
    my $scope = ws_scope(path => '/ws');
    my $receive = sub { };
    my $send = sub { };

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);

    is($ws->raw_path, '/ws', 'raw_path defaults to path');
    is($ws->query_string, '', 'query_string defaults to empty');
    is($ws->scheme, 'ws', 'scheme defaults to ws');
    is($ws->http_version, '1.1', 'http_version defaults to 1.1');
    is($ws->subprotocols, [], 'subprotocols defaults to empty array');
};

subtest 'connection is the scope\'s pagi.connection' => sub {
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub {}, send => sub {});
    ref_is($ws->connection, $scope->{'pagi.connection'}, 'the server-supplied object');
};

{
    package Local::Connection;
    sub on_end {}
}

subtest 'construction does not probe unused connection methods' => sub {
    my $connection = bless {}, 'Local::Connection';
    my $scope = {type => 'websocket', headers => [], 'pagi.connection' => $connection};
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub {}, send => sub {});
    ref_is $ws->connection, $connection;
};

done_testing;

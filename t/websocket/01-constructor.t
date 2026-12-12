#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope);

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

    # Verify internal state
    is($ws->connection_state, 'connecting', 'initial state is connecting');
    is($ws->close_code, undef, 'close_code starts undefined');
    is($ws->close_reason, undef, 'close_reason starts undefined');
    ok($ws->{scope} == $scope, 'scope is stored');
    ok($ws->{receive} == $receive, 'receive is stored');
    ok($ws->{send} == $send, 'send is stored');
};

subtest 'dies on non-websocket scope type' => sub {
    my $scope = { type => 'http', headers => [] };
    my $receive = sub { };
    my $send = sub { };

    like(
        dies { PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send) },
        qr/websocket/i,
        'dies with message about websocket'
    );
};

subtest 'dies without required parameters' => sub {
    like(
        dies { PAGI::WebSocket->new() },
        qr/scope/i,
        'dies without scope'
    );

    my $scope = ws_scope();
    like(
        dies { PAGI::WebSocket->new(scope => $scope) },
        qr/receive/i,
        'dies without receive'
    );

    my $receive = sub { };
    like(
        dies { PAGI::WebSocket->new(scope => $scope, receive => $receive) },
        qr/send/i,
        'dies without send'
    );
};

subtest 'dies on invalid parameter types' => sub {
    like(
        dies { PAGI::WebSocket->new(scope => "not_a_hash", receive => sub {}, send => sub {}) },
        qr/hashref/i,
        'dies when scope is not a hashref'
    );

    my $scope = ws_scope();
    like(
        dies { PAGI::WebSocket->new(scope => $scope, receive => "not_a_coderef", send => sub {}) },
        qr/receive.*coderef/i,
        'dies when receive is not a coderef'
    );

    like(
        dies { PAGI::WebSocket->new(scope => $scope, receive => sub {}, send => "not_a_coderef") },
        qr/send.*coderef/i,
        'dies when send is not a coderef'
    );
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

subtest 'a websocket scope without pagi.connection is refused' => sub {
    like(
        dies { PAGI::WebSocket->new(scope => { type => 'websocket', headers => [] }, receive => sub {}, send => sub {}) },
        qr/^PAGI::WebSocket requires a pagi\.connection object/,
        'a connection object is required',
    );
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

#!/usr/bin/env perl
use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use Future;
use JSON::MaybeXS;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope);

# Helper to create connected WebSocket
sub create_ws {
    my ($send_cb) = @_;
    my @sent;
    $send_cb //= sub { push @sent, $_[0]; Future->done };

    my $scope = ws_scope();
    my $receive = sub { Future->done({ type => 'websocket.connect' }) };

    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send_cb);
    $ws->accept->get;

    return ($ws, \@sent);
}

subtest 'send_text sends text frame' => sub {
    my ($ws, $sent) = create_ws();
    @$sent = ();

    $ws->send_text('Hello, World!')->get;

    is(scalar @$sent, 1, 'one event sent');
    is($sent->[0]{type}, 'websocket.send', 'correct event type');
    is($sent->[0]{text}, 'Hello, World!', 'text content');
    ok(!exists $sent->[0]{bytes}, 'no bytes key');
};

subtest 'send_bytes sends binary frame' => sub {
    my ($ws, $sent) = create_ws();
    @$sent = ();

    my $binary = "\x00\x01\x02\xFF";
    $ws->send_bytes($binary)->get;

    is(scalar @$sent, 1, 'one event sent');
    is($sent->[0]{type}, 'websocket.send', 'correct event type');
    is($sent->[0]{bytes}, $binary, 'bytes content');
    ok(!exists $sent->[0]{text}, 'no text key');
};

{
    package Local::Count;
    use overload '0+' => sub { 42 }, fallback => 1;
}

{
    package Local::Broken;
    use overload '""' => sub { die "no text\n" };
}

subtest 'text, bytes and close reasons use Perl stringification' => sub {
    my ($ws, $sent) = create_ws();
    my $count = bless {}, 'Local::Count';
    $ws->send_text($count)->get;
    ok !ref $sent->[-1]{text}, 'text is a string';
    is $sent->[-1]{text}, '42', 'text';
    $ws->send_bytes($count)->get;
    ok !ref $sent->[-1]{bytes}, 'bytes are a string';
    is $sent->[-1]{bytes}, '42', 'bytes';
    $ws->close(1000, $count)->get;
    ok !ref $sent->[-1]{reason}, 'reason is a string';
    is $sent->[-1]{reason}, '42', 'close reason';
};

subtest 'a stringification error fails the Future before sending' => sub {
    my ($ws, $sent) = create_ws();
    my $before = @$sent;
    my $failed = $ws->send_text(bless {}, 'Local::Broken');
    ok $failed->is_failed;
    is scalar $failed->failure, "no text\n", 'original error';
    is scalar @$sent, $before, 'no new event';
};

subtest 'send_json encodes and sends as text' => sub {
    my ($ws, $sent) = create_ws();
    @$sent = ();

    my $data = { action => 'greet', name => 'Alice', count => 42 };
    $ws->send_json($data)->get;

    is(scalar @$sent, 1, 'one event sent');
    is($sent->[0]{type}, 'websocket.send', 'correct event type');

    my $decoded = decode_json($sent->[0]{text});
    is($decoded, $data, 'JSON decoded correctly');
};

subtest 'send_json handles arrays' => sub {
    my ($ws, $sent) = create_ws();
    @$sent = ();

    my $data = [1, 2, 3, 'four'];
    $ws->send_json($data)->get;

    my $decoded = decode_json($sent->[0]{text});
    is($decoded, $data, 'array encoded correctly');
};

subtest 'send_json handles nested structures' => sub {
    my ($ws, $sent) = create_ws();
    @$sent = ();

    my $data = {
        users => [
            { id => 1, name => 'Alice' },
            { id => 2, name => 'Bob' },
        ],
        meta => { total => 2 },
    };
    $ws->send_json($data)->get;

    my $decoded = decode_json($sent->[0]{text});
    is($decoded, $data, 'nested structure encoded correctly');
};

subtest 'send methods fail when closed' => sub {
    my ($ws, $sent) = create_ws();
    $ws->close->get;

    like(
        dies { $ws->send_text('test')->get },
        qr/closed/i,
        'send_text dies when closed'
    );

    like(
        dies { $ws->send_bytes('test')->get },
        qr/closed/i,
        'send_bytes dies when closed'
    );

    like(
        dies { $ws->send_json({ test => 1 })->get },
        qr/closed/i,
        'send_json dies when closed'
    );
};

subtest 'the send Future reports a failure while the socket stays open' => sub {
    my $error = bless {}, 'Local::SendError';
    my ($ws) = create_ws(sub {
        $_[0]{type} eq 'websocket.send' ? Future->fail($error) : Future->done
    });
    is scalar $ws->send_text('hello')->failure, exact_ref($error);
    ok $ws->is_connected;
    $ws->close->get;
};

subtest 'byte messages are octets, including high bytes' => sub {
    my ($ws, $sent) = create_ws();
    my $bytes = "\x85\xA0\xC3\xA0\xC9";
    utf8::upgrade($bytes);
    $ws->send_bytes($bytes)->get;
    is $sent->[-1]{bytes}, "\x85\xA0\xC3\xA0\xC9";
    ok !utf8::is_utf8($sent->[-1]{bytes});
    like scalar $ws->send_bytes("\x{2600}")->failure, qr/send_bytes requires octets/;
    $ws->close->get;
};

done_testing;

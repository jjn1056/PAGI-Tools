use v5.24;
use warnings;
use Test2::V0;
use JSON::PP ();
use Future::AsyncAwait;
use PAGI::Test::Client;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);

{
    package Local::String;
    use overload '""' => sub { 'red' }, fallback => 1;
    package Local::BadString;
    use overload '""' => sub { die "cannot stringify\n" }, fallback => 1;
    package Local::Feed;
    use parent 'PAGI::SSE';
    sub json_codec { $_[0]{codec} //= JSON::PP->new->allow_nonref->canonical }
}

my @wire;
my $gate = Future->new;
my $sse = Local::Feed->new(scope => sse_scope(), receive => sub { die },
    send => sub { push @wire, $_[0]; $_[0]{type} eq 'sse.start' ? $gate : Future->done });
ok $sse->send('early')->is_failed;
my $start = $sse->start;
ok $sse->keepalive(10)->is_failed;
is scalar @wire, 1;
$gate->done;
$start->get;
my $text = "line one\n\x{1f642}";
$sse->send($text)->get;
is $wire[-1], {type => 'sse.send', data => $text};
$sse->send('')->get;
is $wire[-1]{data}, '';
$sse->send_comment('quiet')->get;
is $wire[-1], {type => 'sse.comment', comment => 'quiet'};
$sse->keepalive(15, 'ping')->get;
is $wire[-1], {type => 'sse.keepalive', interval => 15, comment => 'ping'};
$sse->keepalive(0)->get;
is $wire[-1], {type => 'sse.keepalive', interval => 0, comment => ''};
my $obj = bless {}, 'Local::String';
$sse->send_event(data => $obj, id => '', event => 'progress', retry => 0)->get;
is $wire[-1], {type => 'sse.send', data => 'red', event => 'progress', id => '', retry => 0};
for my $method (qw(send send_comment)) {
    my $future;
    ok lives { $future = $sse->$method(bless {}, 'Local::BadString') }, "$method returns a Future";
    like scalar $future->failure, qr/cannot stringify/ if $future;
}
my $value = { z => 42, a => $text };
for my $method (qw(send_event send_json)) {
    $sse->$method($method eq 'send_event' ? (data => $value) : ($value))->get;
    is(JSON::PP->new->decode($wire[-1]{data}), $value, 'character JSON');
    like $wire[-1]{data}, qr/^\{"a":/, 'subclass codec used';
}
$sse->send_json(undef)->get;
is $wire[-1]{data}, 'null';

my $client = PAGI::Test::Client->new(app => async sub {
    my ($scope, $receive, $send) = @_;
    my $feed = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
    await $feed->start;
    my $bad = $feed->send_event(data => 'update', retry => -1);
    like dies { $bad->get }, qr/retry/;
    await $feed->close;
});
$client->sse('/');
for my $when (qw(before during)) {
    subtest "drop $when a data send" => sub {
        my $gate = Future->new;
        my @sent;
        my $feed = PAGI::SSE->new(scope => sse_scope(), receive => sub { die }, send => sub {
            push @sent, $_[0]{type};
            return $_[0]{type} eq 'sse.start' ? Future->done : $gate;
        });
        $feed->start->get;
        $feed->connection->_mark_disconnected('client_closed') if $when eq 'before';
        my $write = $feed->send('ready');
        $feed->connection->_mark_disconnected('client_closed') if $when eq 'during';
        ok !$write->is_ready, 'the send owns the failure';
        my @lost = ("lost\n", 'pagi.disconnected', 'client_closed', 'trace');
        $gate->fail(@lost) unless $write->is_ready;
        is [$write->failure], \@lost;
        is \@sent, [qw(sse.start sse.send)];
        ok $feed->_was_accepted && !$feed->is_connected;
    };
}

done_testing;

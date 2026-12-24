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
    sub send_event {
        my ($self, %fields) = @_;
        push @{$self->{seen}}, { %fields };
        return $self->SUPER::send_event(%fields);
    }
}

my @wire;
my $gate = Future->new;
my $sse = Local::Feed->new(scope => sse_scope(), receive => sub { die },
    send => sub { push @wire, $_[0]; $_[0]{type} eq 'sse.start' ? $gate : Future->done });
ok !$sse->can('send'), 'choose text or JSON explicitly';
my $start = $sse->start;
ok $sse->keepalive(10)->is_failed;
is scalar @wire, 1;
$gate->done;
$start->get;
my $text = "line one\n\x{1f642}";
my $value = { z => 42, a => $text };
is $sse->send_json($value, event => 'report', id => '42', retry => 0)->get, $sse;
my $json = $wire[-1]{data};
is(JSON::PP->new->decode($json), $value, 'character JSON');
like $json, qr/^\{"a":/, 'subclass codec used';

my $obj = bless {}, 'Local::String';
is $sse->send_text($obj, event => 'progress', id => '', retry => 0)->get, $sse;
my %saved = (event => 'replay', data => '{"ready":true}');
is $sse->send_event(%saved)->get, $sse;

my @expected = (
    {data => $json, event => 'report', id => '42', retry => 0},
    {data => 'red', event => 'progress', id => '', retry => 0},
    {data => '{"ready":true}', event => 'replay'},
);
is $sse->{seen}, \@expected, 'one override sees prepared text, JSON and replay exactly once';
is [@wire[1 .. $#wire]], [map { +{type => 'sse.send', %$_} } @expected], 'one send per event';

$sse->send_comment('quiet')->get;
is $wire[-1], {type => 'sse.comment', comment => 'quiet'};
$sse->keepalive(15, 'ping')->get;
is $wire[-1], {type => 'sse.keepalive', interval => 15, comment => 'ping'};
$sse->keepalive(0)->get;
is $wire[-1], {type => 'sse.keepalive', interval => 0, comment => ''};
is scalar @{$sse->{seen}}, 3, 'comments and heartbeats bypass the data hook';

for my $string ('ready', '', '0', $text) {
    $sse->send_text($string, event => undef, id => undef, retry => undef)->get;
    is $wire[-1], {type => 'sse.send', data => $string}, 'text is preserved';
}
$sse->send_text('actual', data => 'ignored', type => 'sse.close')->get;
is $wire[-1], {type => 'sse.send', data => 'actual'};
$sse->send_json('ready', data => 'ignored', type => 'sse.close')->get;
is $wire[-1], {type => 'sse.send', data => '"ready"'};
$sse->send_json(undef)->get;
is $wire[-1]{data}, 'null';

my $sent = scalar @wire;
for my $method (qw(send_text send_comment)) {
    my $future;
    ok lives { $future = $sse->$method(bless {}, 'Local::BadString') }, "$method returns a Future";
    like scalar $future->failure, qr/cannot stringify/ if $future;
}
ok $sse->send_json(sub {})->is_failed, 'encoding failure reaches the Future';
is scalar @wire, $sent, 'conversion failures write nothing';

my $client = PAGI::Test::Client->new(app => async sub {
    my ($scope, $receive, $send) = @_;
    my $feed = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
    await $feed->start;
    my $bad = $feed->send_event(data => 'update', retry => -1);
    like dies { $bad->get }, qr/retry/;
    my $record = $feed->send_event(data => { value => 1 });
    like dies { $record->get }, qr/sse\.send 'data' must be a string/, 'no implicit JSON';
    my $missing = $feed->send_text(undef);
    like dies { $missing->get }, qr/sse\.send 'data' must be a string/, 'undef is not empty text';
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
        my $write = $feed->send_text('ready');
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

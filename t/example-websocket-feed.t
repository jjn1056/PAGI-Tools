use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Test::Client;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
$SIG{ALRM} = sub { die "example test timed out\n" };
alarm 30;

use Future::IO;
my $app = do './examples/websocket/feed.pl' or die $@ || $!;
my (@log, @wire, @ticks, $call, $audit, $delivery, $entered, $input, $closing);
my $reads = 0;
local $SIG{__WARN__} = sub { push @log, @_ };
no warnings 'redefine';
my $sleep = Future::IO->can('sleep');
local *Future::IO::sleep = sub {
    return $sleep->(@_) unless $_[1] == 1;
    push @ticks, Future->new;
    return $ticks[-1];
};
my $client = PAGI::Test::Client->new(app => sub {
    my ($scope, $receive, $send) = @_;
    my $wrapped = async sub {
        ++$reads;
        my $event = await $receive->();
        if ($delivery && $event->{type} eq 'websocket.receive') {
            ++$entered;
            await $delivery;
        }
        return $event;
    };
    return $call = $app->($scope, sub { $input = $wrapped->() }, async sub {
        my ($event) = @_;
        $closing = $ticks[-1]->is_ready if $event->{type} eq 'websocket.close';
        push @wire, $event->{type};
        await $send->($event);
        await $audit if $audit && $event->{type} eq 'websocket.send';
    });
});

my $local = $client->websocket('/feed', close_mode => 'manual');
$ticks[-1]->done;
is $local->receive_json, {tick => 1};
my $idle = $ticks[-1];
$local->send_text('hello');
ok !$idle->is_ready, 'another command leaves the idle pull alone';
$local->send_text('bye');
ok $idle->is_cancelled, 'local stop interrupts the pull before peer acknowledgement';
is $local->close_code, 1000;
is [splice @wire], [qw(websocket.accept websocket.send websocket.close)];
ok $closing, 'the idle pull stopped before the application sent Close';
$local->close;    # the peer acknowledges the application Close
$local->complete_close;
ok $call->is_done;
is [splice @log], ["ticks unsubscribed\n"];

my $gone = $client->websocket('/feed');
$gone->close;
ok $ticks[-1]->is_cancelled && $call->is_done;
is [splice @wire], ['websocket.accept'], 'peer Close needs no application reply';
is [splice @log], ["ticks unsubscribed\n"];

for my $fail (0, 1) {
    $audit = Future->new;
    my $peer = $client->websocket('/feed');
    $ticks[-1]->done;
    is $peer->receive_json, {tick => 1};
    local $PAGI::Test::_Drive::TIMEOUT = 0; # only this test can release $audit
    $fail ? $peer->close : $peer->send_text('bye');
    ok !$call->is_ready && !$audit->is_ready;
    is \@log, [];
    if ($fail) {
        $audit->fail("audit failed\n");
        is scalar $call->failure, "audit failed\n";
        is [splice @wire], [qw(websocket.accept websocket.send)];
    } else {
        $audit->done;
        $peer->pump;
        ok $call->is_done;
        is [splice @wire], [qw(websocket.accept websocket.send websocket.close)];
    }
    is [splice @log], ["ticks unsubscribed\n"];
}

$audit = undef;
subtest 'middleware holds bye across ticks and the original reader delivers it' => sub {
    $delivery = Future->new;
    my $peer = $client->websocket('/feed');
    $peer->send_text('bye');
    is $entered, 1;
    my $before = $reads;
    for my $number (1 .. 3) {
        $ticks[-1]->done;
        is $peer->receive_json, {tick => $number};
    }
    ok !$delivery->is_ready, 'the pending middleware audit is still owned';
    is $reads, $before, 'no replacement receive';
    $delivery->done unless $delivery->is_ready;
    ok $call->is_done && $ticks[-1]->is_cancelled;
    is $peer->close_code, 1000;
    is [splice @wire], ['websocket.accept', ('websocket.send') x 3, 'websocket.close'];
    is [splice @log], ["ticks unsubscribed\n"];
    $peer->close unless $peer->is_closed;
};

for my $failure (0, 1) {
    subtest "a command settles during a held send (failure=$failure)" => sub {
        $audit = Future->new;
        $delivery = Future->new;
        $entered = 0;
        my $peer = $client->websocket('/feed');
        $ticks[-1]->done;
        $peer->send_text('bye');
        is $entered, 1, 'the command reader runs during the send';
        my $error = bless {}, 'Local::ReceiveError';
        $failure ? $delivery->fail($error) : $delivery->done;
        ok !$call->is_ready && !$audit->is_ready;
        is \@log, [];
        is \@wire, [qw(websocket.accept websocket.send)];
        my $pulls = scalar @ticks;
        $audit->done;
        is scalar @ticks, $pulls, 'no new read';
        if ($failure) {
            ok $call->is_failed;
            is scalar $call->failure, exact_ref($error) if $call->is_failed;
            is [splice @wire], [qw(websocket.accept websocket.send)];
        } else {
            ok $call->is_done;
            is [splice @wire], [qw(websocket.accept websocket.send websocket.close)];
        }
        is [splice @log], ["ticks unsubscribed\n"];
    };
}

for my $fail (0, 1) {
    subtest "disconnect with a receive audit still running (failure=$fail)" => sub {
        $delivery = Future->new;
        $audit = undef;
        my $peer = $client->websocket('/feed');
        $peer->send_text('bye');
        local $PAGI::Test::_Drive::TIMEOUT = 0; # only this test can release $delivery
        $peer->close;
        ok $ticks[-1]->is_cancelled && !$delivery->is_ready && !$call->is_ready;
        is [splice @wire], ['websocket.accept'];
        if ($fail) {
            $delivery->fail("late audit failure\n");
            is scalar $call->failure, "late audit failure\n";
        } else {
            $delivery->done;
            ok $call->is_done;
        }
        is [splice @log], ["ticks unsubscribed\n"];
    };
}

subtest 'an interrupted tick cannot hide a later command audit failure' => sub {
    $delivery = Future->new;
    $audit = Future->new;
    my $peer = $client->websocket('/feed');
    $ticks[-1]->done;
    $peer->send_text('bye');
    $peer->simulate_abnormal_close(reason => 'client_closed');
    $audit->fail("interrupted\n", 'pagi.disconnected', 'client_closed');
    ok !$delivery->is_ready && !$call->is_ready, 'still waiting for the command';
    is \@log, [];
    my @error = ("command audit failed\n", 'storage', 42);
    $delivery->fail(@error);
    is [$call->failure], \@error;
    is [splice @wire], [qw(websocket.accept websocket.send)];
    is [splice @log], ["ticks unsubscribed\n"];
};

for my $fail (0, 1) {
    subtest "an interrupted tick waits for cleanup (unsubscribe failed=$fail)" => sub {
        $delivery = undef;
        $audit = Future->new;
        my $cleanup = Future->new;
        my $closes = 0;
        no warnings 'once';
        local *Ticks::unsubscribe = sub { ++$closes; return $cleanup };
        my $peer = $client->websocket('/feed');
        $ticks[-1]->done;
        $peer->simulate_abnormal_close(reason => 'client_closed');
        is $closes, 0, 'the send is still in flight';
        my @left = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'tick');
        $audit->fail(@left);
        is $closes, 1;
        ok !$call->is_ready;
        my @error = ("unsubscribe failed\n", 'storage', 52);
        $fail ? $cleanup->fail(@error) : $cleanup->done;
        is [$call->failure], $fail ? \@error : \@left;
        is [splice @wire], [qw(websocket.accept websocket.send)];
        is \@log, [];
    };
}

subtest 'a failed feed releases the command read' => sub {
    $delivery = $audit = undef;
    my $peer = $client->websocket('/feed');
    $ticks[-1]->fail("source failed\n");
    ok $call->is_failed && $input->is_done, 'abort woke the pending receive';
    is scalar $call->failure, "source failed\n" if $call->is_failed;
    is [splice @wire], ['websocket.accept'];
    is [splice @log], ["ticks unsubscribed\n"];
};

alarm 0;
done_testing;

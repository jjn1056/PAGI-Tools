#!/usr/bin/env perl
# PAGI::Test::ConnectionState->cancel_on_end: the contract of
# PAGI::Spec::Www 0.7 "Connection Object Interface", through the test client,
# so an application that uses the method can be tested without a server.
use strict;
use warnings;
use Test2::V0;
use Future;
use Scalar::Util qw(weaken);
use PAGI::Test::ConnectionState;
$SIG{ALRM} = sub { die "contract timed out\n" };
alarm 30;
use Future::AsyncAwait;
use Future::IO;
use Time::HiRes qw(time);

use PAGI::Test::Client;

my $NOT_A_FUTURE = "cancel_on_end's callback must return a Future, the work to stop when the scope ends (an async sub returns one)\n";
my $CANCELLED    = "the work given to cancel_on_end was cancelled while the scope was still open\n";

sub start  { $_[0]->({ type => 'http.response.start', status => 200, headers => [['content-type', 'text/plain']] }) }
sub finish { $_[0]->({ type => 'http.response.body', body => $_[1] // "done\n", more => 0 }) }
sub caught { my ($f) = @_; return eval { $f->get; 1 } ? 'no error' : $@ }

# Runs Future::IO turns until $cond holds, or for at most $secs.
sub wait_for {
    my ($cond, $secs) = @_;
    my $deadline = time + ($secs // 5);
    Future::IO->sleep(0.01)->get until $cond->() || time > $deadline;
    return $cond->();
}

sub client_for {
    my ($app) = @_;
    return PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        await $app->($scope->{'pagi.connection'}, $send);
    });
}

subtest 'the work finishes on an open scope: values, still connected' => sub {
    my $seen;
    my $res = client_for(async sub {
        my ($conn, $send) = @_;
        await start($send);
        $seen = {
            values => [ await $conn->cancel_on_end(async sub { (7, 'seven') }) ],
            false  => [ await $conn->cancel_on_end(sub { Future->done(0) }) ],
            connected => $conn->is_connected,
        };
        await finish($send);
    })->get('/');
    is $res->content, "done\n", 'response completed';
    is $seen, { values => [7, 'seven'], false => [0], connected => 1 }, 'preserves both values and zero';
};

subtest 'the client leaves: the work is cancelled before the call resolves' => sub {
    my $seen;
    my $stream = client_for(async sub {
        my ($conn, $send) = @_;
        await start($send);
        await $send->({ type => 'http.response.body', body => "started\n", more => 1 });
        my $work;
        my @r = await $conn->cancel_on_end(sub { $work = Future::IO->sleep(30) });
        $seen = { result => \@r, cancelled => $work->is_cancelled ? 1 : 0,
                  connected => $conn->is_connected, reason => $conn->disconnect_reason };
    })->stream('/');
    is $stream->receive_chunk(timeout => 3), "started\n", 'the body began';
    $stream->close;
    ok wait_for(sub { $seen }), 'the call returned';
    is $seen, { result => [], cancelled => 1, connected => 0, reason => 'client_closed' },
        'no value; the work already cancelled on the first line after await; the end reported';
};

# Through stream(): get() holds an end the app's own send made until the app
# returns (PAGI-Tools open issues, 2026-11-24), and this work waits past it.
subtest 'a clean end cancels pending work too' => sub {
    my $seen;
    my $stream = client_for(async sub {
        my ($conn, $send) = @_;
        await start($send);
        my $work;
        my $call = $conn->cancel_on_end(sub { $work = Future::IO->sleep(30) });
        await finish($send, "last\n");
        my @r = await $call;
        $seen = { result => \@r, cancelled => $work->is_cancelled ? 1 : 0,
                  connected => $conn->is_connected, reason => $conn->disconnect_reason };
    })->stream('/');
    is $stream->receive_chunk(timeout => 3), "last\n", 'the terminal body went';
    is $stream->receive_chunk(timeout => 3), undef, 'and the response is over';
    ok wait_for(sub { $seen }), 'the call returned';
    is $seen, { result => [], cancelled => 1, connected => 0, reason => undef },
        'no value; cancelled on the first line after await; a clean end';
};

# The test client delivers the end before the disconnect event reaches
# $receive (the spec leaves that order open), so the read loop is cancelled
# rather than returning on its own. PAGI-Server's contract test covers the
# other order.
subtest 'a read loop waiting on $receive when the client leaves: not connected' => sub {
    my $seen;
    my $stream = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        my $conn = $scope->{'pagi.connection'};
        await start($send);
        await $send->({ type => 'http.response.body', body => "started\n", more => 1 });
        my @r = await $conn->cancel_on_end(async sub {
            while (1) {
                my $event = await $receive->();
                return 'saw the disconnect' if $event->{type} eq 'http.disconnect';
            }
        });
        $seen = { result => \@r, connected => $conn->is_connected, reason => $conn->disconnect_reason };
    })->stream('/');
    is $stream->receive_chunk(timeout => 3), "started\n", 'the body began';
    $stream->close;
    ok wait_for(sub { $seen }), 'the call returned';
    is $seen, { result => [], connected => 0, reason => 'client_closed' },
        'no value; the scope has ended';
};

subtest 'failures keep their error' => sub {
    my %seen;
    my %code = (
        'work-fails'   => async sub { await Future::IO->sleep(0.01); die "database went away\n" },
        'code-dies'    => sub { die "no database handle\n" },
        'not-a-future' => sub { 42 },
    );
    for my $case (sort keys %code) {
        client_for(async sub {
            my ($conn, $send) = @_;
            await start($send);
            my $call = $conn->cancel_on_end($code{$case});
            await $call->else(sub { Future->done });
            $seen{$case} = caught($call);
            await finish($send);
        })->get('/');
    }
    is $seen{'work-fails'},   "database went away\n", 'the work failing';
    is $seen{'code-dies'},    "no database handle\n", '$code dying';
    is $seen{'not-a-future'}, $NOT_A_FUTURE,          'a non-Future';
};

subtest 'cancelled from outside while the scope is open: fails at once' => sub {
    my $seen;
    client_for(async sub {
        my ($conn, $send) = @_;
        await start($send);
        my $work = Future::IO->sleep(10);
        my $t0   = time;
        Future::IO->sleep(0.2)->on_done(sub { $work->cancel })->retain;
        my $call = $conn->cancel_on_end(sub { $work });
        await $call->else(sub { Future->done });
        $seen = { error => caught($call), secs => time - $t0 };
        await finish($send);
    })->get('/');
    is $seen->{error}, $CANCELLED, 'the cancellation, named';
    ok $seen->{secs} < 1, 'not left waiting for the end';
};

subtest 'the caller cancels: the work is cancelled, the scope stays open' => sub {
    my $seen;
    my $res = client_for(async sub {
        my ($conn, $send) = @_;
        await start($send);
        my $work;
        my $call = $conn->cancel_on_end(sub { $work = Future::IO->sleep(30) });
        await Future::IO->sleep(0.05);
        $call->cancel;
        $seen = { cancelled => $work->is_cancelled ? 1 : 0, connected => $conn->is_connected };
        await finish($send, "still serving\n");
    })->get('/');
    is $res->content, "still serving\n", 'the app answered afterwards';
    is $seen, { cancelled => 1, connected => 1 }, 'work cancelled; scope open';
};

subtest 'a call on an ended scope skips $code and resolves on a later turn' => sub {
    my $seen;
    client_for(async sub {
        my ($conn, $send) = @_;
        await start($send);
        await finish($send);
        my $ran  = 0;
        my $call = $conn->cancel_on_end(sub { $ran = 1; Future->done('ran') });
        my $ready_in_call = $call->is_ready ? 1 : 0;
        my @r = await $call;
        $seen = { ran => $ran, ready_in_call => $ready_in_call, result => \@r };
    })->get('/');
    ok wait_for(sub { $seen }), 'it resolved';
    is $seen, { ran => 0, ready_in_call => 0, result => [] }, 'skipped; later; no value';
};

subtest '$code ends its own scope' => sub {
    my %seen;
    my %code = (
        done    => sub { my ($conn) = @_; $conn->abort('stopping'); Future->done(42) },
        fail    => sub { my ($conn) = @_; $conn->abort('stopping'); Future->fail("database failed\n") },
        pending => sub { my ($conn, $w) = @_; $conn->abort('stopping'); $$w = Future::IO->sleep(30) },
    );
    for my $case (sort keys %code) {
        client_for(async sub {
            my ($conn, $send) = @_;
            await start($send);
            my $work;
            my $call = $conn->cancel_on_end(sub { $code{$case}->($conn, \$work) });
            await $call->else(sub { Future->done });
            $seen{$case} = $call->is_failed ? caught($call)
                : { result => [ $call->get ], connected => $conn->is_connected,
                    ($work ? (cancelled => $work->is_cancelled ? 1 : 0) : ()) };
        })->get('/');
    }
    ok wait_for(sub { keys %seen == 3 }), 'all three resolved';
    is $seen{done},    { result => [42], connected => 0 }, 'a settled Future: value; the scope has ended';
    is $seen{fail},    "database failed\n", 'a settled failure keeps its error';
    is $seen{pending}, { result => [], connected => 0, cancelled => 1 }, 'a pending Future is cancelled by the end';
};

subtest 'a call from an on_end callback' => sub {
    my $seen;
    client_for(async sub {
        my ($conn, $send) = @_;
        $conn->on_end(sub {
            my $ran  = 0;
            my $call = $conn->cancel_on_end(sub { $ran = 1; Future->done });
            my $ready_in_call = $call->is_ready ? 1 : 0;
            $call->on_done(sub { $seen = { ran => $ran, ready_in_call => $ready_in_call, result => [@_] } })->retain;
        });
        await start($send);
        await finish($send);
    })->get('/');
    ok wait_for(sub { $seen }), 'it resolved';
    is $seen, { ran => 0, ready_in_call => 0, result => [] }, 'skipped; later; no value';
};

subtest 'application code dying in the end delivery strands nothing' => sub {
    my $seen;
    my $warnings = warnings {
        my $stream = client_for(async sub {
            my ($conn, $send) = @_;
            await start($send);
            await $send->({ type => 'http.response.body', body => "started\n", more => 1 });
            my %ended;
            $conn->on_end(sub { $ended{on_end} = 1 });
            $conn->end_future->on_done(sub { $ended{end_future} = 1 })->retain;
            my $exploding_work = Future::IO->sleep(30);
            $exploding_work->on_cancel(sub { die "on_cancel exploded\n" });
            my $first  = $conn->cancel_on_end(sub { $exploding_work });
            my $second = $conn->cancel_on_end(sub { Future::IO->sleep(30) });
            $second->on_done(sub { die "on_done exploded\n" });
            my @third = await $conn->cancel_on_end(sub { Future::IO->sleep(30) });
            await Future::IO->sleep(0.05);
            $seen = { %ended, third => \@third,
                first  => [ $first->is_done ? $first->get : 'not done' ],
                second => [ $second->is_done ? $second->get : 'not done' ] };
        })->stream('/');
        $stream->receive_chunk(timeout => 3);
        $stream->close;
        wait_for(sub { $seen });
    };
    is $seen, { first => [], second => [], third => [], on_end => 1, end_future => 1 },
        'every call resolved with no value; on_end ran; end_future resolved';
    is scalar(grep { /exploded/ } @$warnings), 2, 'each death warned' or diag join '', @$warnings;
};

sub new_state { PAGI::Test::ConnectionState->new }
sub drive_until { wait_for($_[0], 3) }

subtest 'work can win after the state changes and before notification' => sub {
    my $conn = new_state();
    my $work = Future->new;
    my $wait = $conn->cancel_on_end(sub { $work });
    {
        local $conn->{_defer_notifications} = 1;
        $conn->_mark_complete;
        ok !$conn->is_connected && !$wait->is_ready;
        $work->done(0, 'late');
    }
    $conn->_deliver_notifications;
    is [$wait->get], [0, 'late'];
};

subtest 'the factory returns the complete result of one operation' => sub {
    my $conn = new_state();
    my $object = {};
    for my $values ([], [undef], [0], [''], [$object], [0, '', undef, $object]) {
        my @expected = map { ref($_) ? exact_ref($_) : $_ } @$values;
        for my $pending (0, 1) {
            my $work = $pending ? Future->new : Future->done(@$values);
            my @calls;
            my $wait = $conn->cancel_on_end(sub { push @calls, [@_]; $work });
            isnt $wait, exact_ref($work), 'distinct wrapper';
            is \@calls, [[]], 'once, no arguments';
            ok !$wait->is_ready if $pending;
            $work->done(@$values) if $pending;
            is [$wait->get], \@expected, 'arity, order and identity';
        }
    }
    my $error = bless {}, 'Local::Exception';
    is scalar $conn->cancel_on_end(sub { die $error })->failure, exact_ref($error);
    for my $pending (0, 1) {
        my $work = Future->new;
        $work->fail($error, 'audit', 42) unless $pending;
        my $wait = $conn->cancel_on_end(sub { $work });
        $work->fail($error, 'audit', 42) if $pending;
        is [$wait->failure], [exact_ref($error), 'audit', 42];
    }
    my $call = $conn->cancel_on_end(sub {
        $conn->abort('stopping');
        Future->fail($error, 'audit', 42);
    });
    is [$call->failure], [exact_ref($error), 'audit', 42], 'abort preserves ready failure';
};

for my $path (qw(factory caller clean abnormal)) {
    subtest "throwing cancellation hook via $path" => sub {
        my $conn = new_state();
        my @warnings;
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my ($attempts, $observed, @resumed) = (0, 0);
        $conn->on_end(sub { ++$observed });
        my $other = Future->new;
        my $second = $conn->cancel_on_end(sub { $other });
        my $work = Future->new;
        $work->on_cancel(sub { ++$attempts; die "cleanup failed\n" });
        my $wait;
        is dies {
            $wait = $conn->cancel_on_end(sub {
                $conn->abort('stopping') if $path eq 'factory';
                $work;
            });
        }, undef, 'no exception escapes the factory path';
        ok $wait && !$wait->is_ready, 'pending on return' or return;
        $wait->on_ready(sub {
            push @resumed, [$attempts, $conn->is_connected, $conn->disconnect_reason];
        });
        if ($path eq 'caller') {
            is dies { $wait->cancel }, undef, 'cancel does not throw';
            ok $wait->is_ready && $wait->is_cancelled;
            ok !$other->is_ready && $conn->is_connected;
            $other->done(7);
            is [$second->get], [7], 'independent wait unaffected';
            $conn->_mark_complete;
        }
        elsif ($path eq 'clean') { $conn->_mark_complete }
        elsif ($path eq 'abnormal') { $conn->_mark_disconnected('client_closed') }
        ok drive_until(sub { $wait->is_ready && $second->is_ready && $observed }), 'all notified';
        my $reason = $path eq 'factory' ? 'app_abort' : $path eq 'abnormal' ? 'client_closed' : undef;
        is \@resumed, [[1, $path eq 'caller' ? 1 : 0, $reason]], 'one settlement after cancellation';
        unless ($path eq 'caller') {
            is [$wait->get], [], 'interrupted';
            is [$second->get], [], 'other wait also settled';
            ok $other->is_cancelled;
        }
        is $observed, 1;
        is $attempts, 1;
        is \@warnings, [match(qr/pagi\.connection callback error: cleanup failed/)], 'one warning';
        is scalar(keys %{$conn->{_until_end}}), 0, 'registry empty';
        weaken(my $weak_wait = $wait);
        undef $wait;
        ok !defined($weak_wait), 'wrapper released while work held';
        weaken(my $weak_work = $work);
        undef $work;
        ok !defined($weak_work), 'work released';
    };
}

subtest 'completed calls leave no references on an open scope' => sub {
    my $conn = new_state();
    my @weak;
    for (1 .. 10_000) {
        my $work = Future->new;
        my $call = $conn->cancel_on_end(sub { $work });
        push @weak, $work, $call;
        weaken($weak[-1]);
        weaken($weak[-2]);
        $work->done(1);
        $call->get;
    }
    is scalar(grep { defined } @weak), 0, 'all calls and work released';
    is scalar(keys %{$conn->{_until_end}}), 0, 'no registrations';
    ok $conn->is_connected;
};

alarm 0;
done_testing;

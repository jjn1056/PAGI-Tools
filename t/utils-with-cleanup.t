use v5.24;
use warnings;
use Test2::V0;
use Test::Lib;
use PAGITest::BrokenException ();
use Future;
use PAGI::Test::ConnectionState;
use PAGI::Utils qw(with_cleanup);

subtest 'wait for both operations, then return only the work results' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my ($work, $cleanup) = (Future->new, Future->new);
    my @outcomes;
    my $call = with_cleanup($conn, sub { $work }, sub {
        push @outcomes, @_;
        return $cleanup;
    });
    is \@outcomes, [];
    $work->done(0, undef, 'last');
    is \@outcomes, ['finished'];
    ok !$call->is_ready, 'still cleaning up';
    $cleanup->done('ignored');
    is [$call->get], [0, undef, 'last'];
    is \@outcomes, ['finished'], 'cleaned up once';
};

subtest 'a disconnect waits for the pending write' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $write = Future->new;
    my @outcomes;
    my $call = with_cleanup($conn, sub { $write }, sub {
        push @outcomes, @_;
        return Future->done;
    });
    $conn->_mark_disconnected('client_closed');
    ok !$write->is_ready && !$call->is_ready;
    is \@outcomes, [];
    $write->done;
    is \@outcomes, ['disconnected'];
    is [$call->get], [], 'empty success survives peer departure';
};

my @lost = ("client left\n", 'pagi.disconnected', 'client_closed', 'send');
my @audit = ("audit failed\n", 'storage', 42);
my @release = ("unsubscribe failed\n", 'feed', 7);
my @other = ("other\n", 'pagi.disconnected', 'app_abort');
for my $case (
    ['success',       [],      'finished',     \@release],
    ['disconnect',    \@lost,  'disconnected', \@release],
    ['handler fault', \@audit, 'failed',       \@audit],
    ['wrong reason',  \@other, 'failed',       \@other],
) {
    my ($name, $failure, $outcome, $expected) = @$case;
    subtest "cleanup failure after $name" => sub {
        my $conn = PAGI::Test::ConnectionState->new;
        my ($work, $cleanup) = (Future->new, Future->new);
        my $call = with_cleanup($conn, sub { $work }, sub {
            is $_[0], $outcome;
            return $cleanup;
        });
        $conn->_mark_disconnected('client_closed') if @$failure;
        @$failure ? $work->fail(@$failure) : $work->done;
        ok !$call->is_ready;
        my $warnings = warnings { $cleanup->fail(@release) };
        is $warnings, $outcome eq 'failed' ? [match qr/unsubscribe failed/] : [];
        is [$call->failure], $expected, 'keep category and all details';
    };
}

subtest 'unprintable cleanup after a storage failure' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $bad = Local::DatabaseError->new;
    my $cleanup = Future->new;
    my $call = with_cleanup($conn, sub { Future->fail(@audit) }, sub { $cleanup });
    my $warnings = warnings { $cleanup->fail($bad) };
    ok $call->is_failed;
    is [$call->failure], \@audit, 'work keeps its category and details' if $call->is_failed;
    is $warnings, [match qr/\Acleanup failed: \[unprintable Local::DatabaseError\]/];
    is $bad->{calls}, 1;
};

subtest 'a primary cleanup failure is never formatted' => sub {
    for my $disconnected (0, 1) {
        my $conn = PAGI::Test::ConnectionState->new;
        $conn->_mark_disconnected('client_closed') if $disconnected;
        my $work = $disconnected ? Future->fail(@lost) : Future->done;
        my $cleanup = Future->new;
        my $bad = Local::DatabaseError->new;
        my $call = with_cleanup($conn, sub { $work }, sub { $cleanup });
        is warnings { $cleanup->fail($bad) }, [];
        ok $call->is_failed;
        is scalar($call->failure), exact_ref($bad) if $call->is_failed;
        is $bad->{calls}, 0;
    }
};

subtest 'immediate failures and synchronous exceptions' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $exception = bless {}, 'Local::Failure';
    my $call = with_cleanup($conn, sub { die $exception }, sub {
        is $_[0], 'failed';
        return Future->done;
    });
    is scalar $call->failure, exact_ref($exception);
    $call = with_cleanup($conn, sub { Future->done }, sub { die "save failed\n" });
    is scalar $call->failure, "save failed\n";
    $conn->_mark_disconnected('client_closed');
    $call = with_cleanup($conn, sub { Future->fail(@lost) }, sub { Future->done });
    is [$call->failure], \@lost;
};

done_testing;

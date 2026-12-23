use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use PAGI::Test::ConnectionState;
use PAGI::Utils qw(abort_after);

my ($timer, $seconds);
no warnings 'redefine';
local *Future::IO::sleep = sub {
    $seconds = $_[1];
    return $timer = Future->new;
};

subtest 'the deadline ends the connection while a send is pending' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $send = Future->new;
    my $work = abort_after($conn, 2.5, sub { $send });
    is $seconds, 2.5;
    is $work, exact_ref($send), 'the caller still owns the send';
    $timer->done;
    is $conn->disconnect_reason, 'app_abort';
    is $conn->disconnect_detail, 'gave up after 2.5s';
    ok !$work->is_ready, 'middleware can still finish';
    my @failure = ("audit failed\n", 'storage', 42);
    $send->fail(@failure);
    is [$work->failure], \@failure, 'the late failure reaches the caller';
};

subtest 'finishing first retires the deadline' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $done = abort_after($conn, 10, sub { Future->done(0, 'ok') });
    is [$done->get], [0, 'ok'];
    ok $timer->is_cancelled;
    my $failed = abort_after($conn, 10, sub { die "could not start\n" });
    is scalar $failed->failure, "could not start\n";
    ok $timer->is_cancelled;
    my $pending = abort_after($conn, 10, sub { Future->new });
    $pending->cancel;
    ok $timer->is_cancelled;
    ok $conn->is_connected, 'no abort on success, failure or caller cancellation';
};

done_testing;

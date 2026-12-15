use strict;
use warnings;
use Test2::V0;
use Future;
use Scalar::Util qw(weaken);
use PAGI::Test::ConnectionState;

for my $clean (0, 1) {
    my $conn = PAGI::Test::ConnectionState->new;
    my (@seen, $later);
    $conn->on_end(sub { push @seen, 'first'; $later->remove });
    $later = $conn->on_end(sub { push @seen, 'removed' });
    $conn->on_end(sub { push @seen, 'last', @_ });
    my $observed = 0;
    $conn->end_future->on_done(sub { ++$observed });
    my $end = $conn->end_future;
    my $disc = $conn->disconnect_future;
    $clean ? $conn->_mark_complete : $conn->_mark_disconnected('client_closed', 'test');
    is \@seen, ['first', 'last', $clean ? (undef, undef) : ('client_closed', 'test')],
        'delivery order, removal during delivery and terminal arguments';
    is $observed, 1, 'a callback on an unretained observer still fires';
    is [$end->get], [$clean ? undef : 'client_closed'];
    is !!$disc->is_ready, !$clean;
    my $late = $conn->on_end(sub { push @seen, 'late' });
    $late->remove;
    $later->remove;
    is $seen[-1], 'late', 'registration after end runs immediately';
}

my $pending = PAGI::Test::ConnectionState->new;
$pending->{_defer_notifications} = 1;
my $calls = 0;
my $registration = $pending->on_end(sub { ++$calls });
my $observer = $pending->end_future;
$pending->_mark_complete;
ok !$pending->is_connected && !$observer->is_ready, 'facts precede delivery';
$registration->remove;
$registration->remove;
delete $pending->{_defer_notifications};
$pending->_deliver_notifications;
is $calls, 0, 'remove while notification queued';
ok $observer->is_done, 'independent observer completed';

my $conn = PAGI::Test::ConnectionState->new;
my @weak;
for (1..10000) {
    my $capture = {};
    my $hook = $conn->on_end(sub { $capture->{seen}++ });
    $hook->remove;
    for my $obj ($capture, $conn->end_future, $conn->disconnect_future) {
        $obj->cancel if ref $obj ne 'HASH';
        push @weak, $obj;
        weaken($weak[-1]);
    }
}
is scalar(grep { defined } @weak), 0, 'retired subscriptions and cancelled observers released';
is scalar(keys %{$conn->{_end_callbacks}}), 0, 'no callback slots left';
my $other = $conn->end_future;
{
    local $SIG{__WARN__} = sub {};
    $conn->end_future->on_done(sub { die "broken observer\n" });
    $conn->on_end(sub { die "broken hook\n" });
    $conn->on_end(sub { ++$calls });
    $conn->_mark_disconnected('client_closed');
}
is $calls, 1, 'throwing observers cannot strand other callbacks';
is $other->get, 'client_closed';
done_testing;

use strict;
use warnings;
use Test2::V0;
use Future;
use Scalar::Util qw(weaken);
use PAGI::Test::ConnectionState;

for my $event (qw(on_complete on_disconnect)) {
    subtest "$event registrations" => sub {
        my $conn = PAGI::Test::ConnectionState->new;
        my (@seen, $later);
        my $other = $event eq 'on_complete' ? 'on_disconnect' : 'on_complete';
        my $same = sub { push @seen, 'same', @_ };
        my $first = $conn->$event(sub { push @seen, 'first'; $later->remove });
        ok $first && $first->can('remove'), 'returns a removable registration' or return;
        $later = $conn->$event($same);
        $conn->$event($same);
        $conn->$other(sub { push @seen, 'wrong outcome' });
        $conn->on_end(sub { push @seen, 'end' });

        if ($event eq 'on_complete') {
            $conn->_mark_complete;
            is \@seen, ['first', 'same', 'end'], 'only the remaining registration fires, with no arguments';
        } else {
            $conn->_mark_disconnected('client_closed', 'test');
            is \@seen, ['first', 'same', 'client_closed', 'test', 'end'], 'remaining callback gets reason and detail';
        }
        $first->remove;
        $later->remove;
        my @late;
        $conn->$event(sub { push @late, 'matched' })->remove;
        $conn->$other(sub { push @late, 'wrong' })->remove;
        is \@late, ['matched'], 'late registration returns an inert handle for either outcome';
    };
}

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
my $completion = $pending->on_complete(sub { ++$calls });
my $observer = $pending->end_future;
$pending->_mark_complete;
ok !$pending->is_connected && !$observer->is_ready, 'facts precede delivery';
$registration->remove;
$registration->remove;
$completion->remove;
delete $pending->{_defer_notifications};
$pending->_deliver_notifications;
is $calls, 0, 'remove while notification queued';
ok $observer->is_done, 'independent observer completed';

my $conn = PAGI::Test::ConnectionState->new;
my @weak;
for (1..10000) {
    my $capture = {};
    for my $event (qw(on_end on_disconnect on_complete)) {
        my $registration = $conn->$event(sub { $capture->{seen}++ });
        $registration->remove;
    }
    for my $obj ($capture, $conn->end_future, $conn->disconnect_future) {
        $obj->cancel if ref $obj ne 'HASH';
        push @weak, $obj;
        weaken($weak[-1]);
    }
}
is scalar(grep { defined } @weak), 0, 'retired subscriptions and cancelled observers released';
for my $event (qw(on_end on_disconnect on_complete)) {
    is scalar(keys %{$conn->{$event}}), 0, "no $event slots left";
}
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

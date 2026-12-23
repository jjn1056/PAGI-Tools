use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Utils qw(elapsed);
use Scalar::Util qw(weaken);

my $end = Future->new;
my $timer = Future->new;
my $delay = elapsed(sub { $timer }, until => $end);
$end->done;
ok !$delay->get && $timer->is_cancelled, 'ending the session retires the timer';
ok !elapsed(sub { die 'factory ran' }, until => $end)->get, 'skip the factory after the end';

$end = Future->new;
ok elapsed(sub { Future->done }, until => $end)->get, 'timer expired';
$timer = Future->new;
$delay = elapsed(sub { $timer }, until => $end);
is warnings { $delay->cancel }, [], 'parent cancellation detaches without warnings';
ok $timer->is_cancelled && !$end->is_ready, 'only the private timer is cancelled';

for my $target (qw(timer signal)) {
    my ($clock, $signal) = (Future->new, Future->new);
    my $wait = elapsed(sub { $clock }, until => $signal);
    my @failure = ("$target failed\n", $target, 42);
    ($target eq 'timer' ? $clock : $signal)->fail(@failure);
    is [$wait->failure], \@failure, "$target failure keeps its category and details";
}

my ($broken, $interrupt) = (Future->new, Future->new);
$broken->on_cancel(sub { die "timer hook died\n" });
my $wake = elapsed(sub { $broken }, until => $interrupt);
is warnings { $interrupt->done }, [match qr/Timer cancellation failed: timer hook died/];
ok $wake->is_done && !$wake->get, 'a throwing timer hook cannot strand the handler';

{
    package Local::Signal;
    use parent -norequire, 'Future';
    our ($source, $registrations);
    sub on_ready {
        ++$registrations if $_[0] == $source;
        shift->SUPER::on_ready(@_);
    }
}
my $signal = $Local::Signal::source = Local::Signal->new;
my @retired;
for (1..1000) {
    my $clock = Future->new;
    my $wait = elapsed(sub { $clock }, until => $signal);
    $clock->done;
    push @retired, $wait;
    weaken($retired[-1]);
}
is $Local::Signal::registrations, 1, 'one callback across a thousand intervals';
is scalar(grep { defined } @retired), 0, 'finished waits released';
$signal->done;
done_testing;

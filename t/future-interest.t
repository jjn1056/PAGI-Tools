use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::Interest;
use PAGI::Utils qw(elapsed);
use Scalar::Util qw(weaken);

my ($source, $stop, $other) = map { Future->new } 1..3;
my $a = Future::Interest->new(until => $stop)->observe($source);
my $b = Future::Interest->new(until => $other)->observe($source);
$stop->done;
is [$a->get], [];
ok !$source->is_ready && !$b->is_ready;
$source->done(0, undef, 'tail');
is [$b->get], [0, undef, 'tail'];
ok !$other->is_ready;
is [Future::Interest->new(until => $stop)->observe($source)->get], [], 'an already ended scope wins';

my $query = Future->new;
my $view = Future::Interest->new(until => $other)->observe($query);
$view->cancel;
ok !$query->is_ready && !$other->is_ready;
my $next = Future::Interest->new(until => $other)->observe($query);
$query->fail("db\n", 'db', 17);
is [$next->failure], ["db\n", 'db', 17];

my $shared = Future->new;
my $one = Future::Interest->new(until => $other)->observe($shared);
my $two = Future::Interest->new(until => $other)->observe($shared);
$one->on_done(sub { $two->cancel });
$shared->done('ok');
ok $one->is_done && $two->is_cancelled, 'one viewer can retire another synchronously';

my $broken_timer = Future->new;
my $interrupt = Future->new;
$broken_timer->on_cancel(sub { die "timer hook died\n" });
my $wake = elapsed(sub { $broken_timer }, until => $interrupt);
is warnings { $interrupt->done }, [match qr/Timer cancellation failed: timer hook died/];
ok $wake->is_done && !$wake->get, 'a throwing timer hook cannot strand the handler';

for my $which (qw(operation signal)) {
    my ($work, $signal) = (Future->new, Future->new);
    my $watch = Future::Interest->new(until => $signal)->observe($work);
    ($which eq 'signal' ? $signal : $work)->cancel;
    like scalar $watch->failure, qr/cancelled upstream/, "$which cancellation is visible";
}

my $timer = Future->new;
my $delay = elapsed(sub { $timer }, until => $other);
$other->done;
ok !$delay->get && $timer->is_cancelled;
ok !elapsed(sub { die 'factory ran' }, until => $other)->get;
my $end = Future->new;
ok elapsed(sub { Future->done }, until => $end)->get;
my $broken = elapsed(sub { Future->fail("clock failed\n") }, until => $end);
is scalar $broken->failure, "clock failed\n";
$timer = Future->new;
$delay = elapsed(sub { $timer }, until => $end);
is warnings { $delay->cancel }, [], "parent cancellation detaches without warnings";
ok $timer->is_cancelled && !$end->is_ready;

{
    package Local::Signal;
    use parent -norequire, 'Future';
    our $registrations = 0;
    sub on_ready { ++$registrations; shift->SUPER::on_ready(@_) }
}
my $signal = Local::Signal->new;
my @retired;
for (1..10000) {
    my $read = Future->new;
    my $watch = Future::Interest->new(until => $signal)->observe($read);
    $read->done($_);
    push @retired, $watch;
    weaken($retired[-1]);
}
is $Local::Signal::registrations, 1, 'one signal callback across 10000 reads';
is scalar(grep { defined } @retired), 0, 'finished views released';
$signal->done;
done_testing;

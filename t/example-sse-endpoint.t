use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
$SIG{ALRM} = sub { die "endpoint timed out\n" };
alarm 20;
my $app = do './examples/endpoint/sse.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my $first = $client->sse('/presence');
is $first->receive_event, hash { field event => 'presence'; field data => '1'; etc };
my $second = $client->sse('/presence');
is $_->receive_event->{data}, '2' for $first, $second;
$first->close;
is $second->receive_event->{data}, '1', 'the remaining subscriber saw the departure';
$second->close;

subtest 'each subscription belongs to one endpoint visit' => sub {
    my (@reads, @log);
    local $SIG{__WARN__} = sub { push @log, @_ };
    no warnings qw(once redefine);
    my $sleep = Future::IO->can('sleep');
    local *Future::IO::sleep = sub {
        return $sleep->(@_) unless $_[1] == 2;
        push @reads, Future->new;
        return $reads[-1];
    };
    my $a = $client->sse('/feed');
    my $b = $client->sse('/feed');
    is $_->receive_event->{data}, 'bulletin 1' for ($a, $b);
    is scalar @reads, 2 or return;
    $a->close;
    ok $reads[0]->is_cancelled && !$reads[1]->is_ready;
    is \@log, ["bulletin unsubscribed\n"];
    $reads[1]->done;
    is $b->receive_event->{data}, 'bulletin 2';
    $b->close;
    ok $reads[2]->is_cancelled;
    is \@log, [("bulletin unsubscribed\n") x 2];
};
alarm 0;
done_testing;

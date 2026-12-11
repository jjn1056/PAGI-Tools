use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/endpoint/sse.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my $first = $client->sse('/presence');
is $first->receive_event, hash { field event => 'presence'; field data => '1'; etc };
my $second = $client->sse('/presence');
is $_->receive_event->{data}, '2' for $first, $second;
$first->close;
is $second->receive_event->{data}, '1', 'the remaining subscriber saw the departure';
$second->close;
done_testing;

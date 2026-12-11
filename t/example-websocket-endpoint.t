use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/endpoint/websocket.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my $alice = $client->websocket('/room');
my $bob = $client->websocket('/room');
$bob->send_text('hello');
is $bob->receive_json, {echo => 'hello', members => 2};
$alice->close;
$bob->send_text('still here');
is $bob->receive_json, {echo => 'still here', members => 1};
$bob->close;
done_testing;

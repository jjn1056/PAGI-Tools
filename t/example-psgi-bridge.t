use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/app/psgi-bridge.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app, headers => {Host => 'localhost:5000'});

is $client->get('/health')->json->{status}, 'ok';
is $client->get('/legacy/orders')->content, "/legacy\n/orders\n";
is $client->get('/legacy', headers => {Host => '127.0.0.1:5000'})->content, "/legacy\n/\n";
my $echo = $client->post('/legacy', body => "a\x00\xFF");
is [$echo->status, $echo->content_type, $echo->content], [200, 'application/octet-stream', "a\x00\xFF"];
is $client->get('/legacy', headers => {Host => 'other.test'})->status, 400;
is $client->get('/health', headers => {Host => 'other.test'})->status, 400;
is $client->get('/legacyapp')->status, 404;

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/middleware/behind-proxy.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my $host = 'chat.example.com';
is $client->get('/health', headers => {host => $host})->status, 200;
is $client->get('/health', headers => {host => 'other.test'})->status, 400;
for my $path ('/rooms/7', '/health/details') {
    my $res = $client->get($path, headers => {host => $host});
    is [$res->status, $res->header('location')], [307, "https://$host$path"];
}
for my $public ($host, 'shop.example.com:8443') {
    my $res = $client->get('/rooms/7', headers => {host => $public, 'X-Forwarded-Proto' => 'https'});
    is [$res->status, $res->text], [200, "https://$public/rooms/7\n"];
}
done_testing;

use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
local $ENV{PAGI_HOME};
my $app = do './examples/request/daily-special/app.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);

my $home = $client->get('/', headers => {accept => 'image/png'});
is $home->status, 200;
like $home->text, qr/Accept/;
like $home->text, qr/Send/;
like $home->text, qr/Reset/;
is $client->get('/other')->status, 404;

my @offers = ('text/html; charset=utf-8', 'application/json',
    'application/vnd.example.special+json; version=1',
    'application/vnd.example.special+json; version=2');
my @data = (
    undef,
    {dish => 'Tomato soup', price_cents => 850},
    {dish => 'Tomato soup', price => '$8.50'},
    {dish => 'Tomato soup', price => {cents => 850, currency => 'USD'}},
);

for my $case (
    ['*/*', 0, 'yes'],
    ['*/*, application/json', 1, 'yes'],
    ['text/html, application/json;q=0.5', 0, 'yes'],
    ['text/html;q=0, */*', 1, 'yes'],
    ['text/html; charset="UTF-8";q=0, text/*', undef, 'no'],
    [$offers[2], 2, 'no'],
    ['application/vnd.example.special+json; version=3', undef, 'no'],
    [$offers[3], 3, 'no'],
) {
    my ($accept, $index, $json) = @$case;
    subtest $accept => sub {
        my $r = $client->get('/special', headers => {accept => $accept});
        is $r->header_all('vary'), ['Accept'];
        is $r->header('x-accepts-json'), $json;
        unless (defined $index) {
            is $r->status, 406;
            is $r->content_type, 'text/plain; charset=utf-8';
            like $r->text, qr/\Q$_\E/ for @offers;
            return;
        }
        is $r->status, 200;
        is $r->content_type, $offers[$index];
        if ($index == 0) {
            like $r->text, qr/Tomato soup/;
            like $r->text, qr/\$8\.50/;
        } else {
            is $r->json, $data[$index];
        }
    };
}

is $client->get('/special')->content_type, $offers[0], 'no Accept field';
is $client->get('/special', headers => {accept => ''})->status, 406, 'empty Accept field';
my $repeated = $client->get('/special', headers => [['accept', 'text/html;q=0'], ['accept', '*/*']]);
is $repeated->content_type, $offers[1], 'both fields count';
done_testing;

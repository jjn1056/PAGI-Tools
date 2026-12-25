use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;
use PAGI::Middleware::GZip;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/request/content-negotiation.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);

my $page = $client->get('/');
is [$page->status, $page->content_type, $page->text],
    [200, 'text/html; charset=utf-8', '<p>2 notes</p>'];
my $api = $client->get('/', headers => {accept => 'application/json'});
is [$api->status, $api->content_type, $api->json], [200, 'application/json', {count => 2}];
my $miss = $client->get('/', headers => {accept => 'image/png'});
is [$miss->status, $miss->content_type, $miss->text],
    [406, 'text/plain; charset=utf-8', 'Not Acceptable'];
is $_->header_all('vary'), ['Accept'] for ($page, $api, $miss);

my $wrapped = PAGI::Test::Client->new(app => PAGI::Middleware::GZip->new->wrap($app));
for my $type (qw(text/html application/json image/png)) {
    my $res = $wrapped->get('/', headers => {accept => $type});
    my @members = sort map { split /,\s*/, lc } @{$res->header_all('vary')};
    is \@members, [qw(accept accept-encoding)], "$type varies with both headers";
}
done_testing;

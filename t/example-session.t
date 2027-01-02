use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
local $ENV{PAGI_SESSION_HEADER};
my $app = do './examples/middleware/session.pl' or die $@ || $!;
my ($a, $b) = map { PAGI::Test::Client->new(app => $app, raise_app_exceptions => 1) } 1..2;
is $a->get('/visits')->json, {visits => 1, name => undef};
is $a->post('/name', body => 'Ada')->status, 204;
is $a->get('/visits')->json, {visits => 2, name => 'Ada'};
is $b->get('/visits')->json, {visits => 1, name => undef};
is $a->post('/reset')->status, 204;
is $a->get('/visits')->json, {visits => 1, name => undef};
is $b->get('/visits')->json->{visits}, 2;
is $a->get('/missing')->status, 404;

my $header = 'X-Session-ID';
my $c = PAGI::Test::Client->new(app => SessionDemo::build_app($header));
my $r = $c->get('/visits');
is $r->header('set-cookie'), undef;
my $id = $r->header($header);
ok length $id;
is $c->get('/visits', headers=>{$header=>$id})->json->{visits}, 2;
is $c->post('/reset', headers=>{$header=>$id})->header($header), '';
is $c->get('/visits', headers=>{$header=>$id})->json->{visits}, 1;
done_testing;

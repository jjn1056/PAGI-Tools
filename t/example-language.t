use v5.24;
use warnings;
use utf8;
use Test2::V0;
use Encode qw(decode);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/request/language.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);

my $plain = $client->get('/');
is $plain->status, 200;
is $plain->header('content-language'), 'en';
is $plain->header('content-encoding'), undef;
is $plain->text, "Enjoy your meal!\n";

my $french = $client->get('/', headers => {
    'accept-language' => 'fr, en;q=0.5',
    'accept-encoding' => 'gzip',
});
is $french->status, 200;
is $french->header('content-language'), 'fr-CA';
is $french->header('content-encoding'), 'gzip';
gunzip \$french->content => \my $bytes or die $GunzipError;
is decode('UTF-8', $bytes), "Bon appétit !\n";

my $british = $client->get('/', headers => {'accept-language' => 'en-GB, fr;q=0.8'});
is $british->status, 200;
is $british->header('content-language'), 'en';
is $british->text, "Enjoy your meal!\n";

my $miss = $client->get('/', headers => {'accept-language' => 'de'});
is $miss->status, 406;
is $miss->header('content-language'), undef;
for my $reply ($plain, $french, $british, $miss) {
    my @members = sort map { split /,\s*/, lc } @{$reply->header_all('vary')};
    is \@members, [qw(accept-encoding accept-language)];
}
done_testing;

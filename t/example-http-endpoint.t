use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/endpoint/http.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my $get = $client->get('/greeting');
is $get->status, 200;
like $get->content, qr/<form method="post">/;
is $client->post('/greeting', form => {name => 'Alice'})->text, 'Hello, Alice';
my $head = $client->head('/greeting');
is [$head->status, $head->content], [200, ''];
for my $field (qw(content-type content-length)) {
    is $head->header($field), $get->header($field), "HEAD retains $field";
}
my $options = $client->options('/greeting');
is [$options->status, $options->content, $options->header_all('allow')],
    [204, '', ['GET, HEAD, OPTIONS, POST']];
my $put = $client->put('/greeting');
is [$put->status, $put->header_all('allow')], [405, ['GET, HEAD, OPTIONS, POST']];
done_testing;

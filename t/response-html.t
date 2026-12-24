use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;
use Test::Lib;
use PAGITest::LowercaseHeaders;

use PAGI::Response::HTML;

# Serves a response for one GET, as a strict server would.
sub get { PAGI::Test::Client->new(app => $_[0])->get('/') }

# The headers the response sent: all but the Date the client adds, as a server does.
sub sent_headers { [grep { $_->[0] ne 'date' } @{ $_[0]->header_pairs }] }

subtest 'markup, sent as UTF-8 HTML' => sub {
    my $res = get(PAGI::Response::HTML->new(content => "<p>Gr\x{fc}\x{df}e</p>"));
    is $res->status, 200, 'status 200';
    is $res->content, "<p>Gr\xc3\xbc\xc3\x9fe</p>", 'the body is the UTF-8 bytes';
    is sent_headers($res),
        [['content-length', 14], ['content-type', 'text/html; charset=utf-8']],
        'the length in bytes, and the HTML type naming the charset';
};

subtest 'charset selects the bytes and the HTML header for this response' => sub {
    my $response = PAGI::Response::HTML->new(content => "<p>\x{20ac}</p>", charset => 'windows-1252');
    is $response->charset, 'windows-1252', 'effective charset';
    my $res = get($response);
    is $res->content, "<p>\x80</p>", 'the euro sign occupies one byte';
    is sent_headers($res), [['content-length', 8], ['content-type', 'text/html; charset=windows-1252']],
        'length and charset match the encoded body';
    like dies { PAGI::Response::HTML->new(content => "\x{1f30d}", charset => 'windows-1252') },
        qr/does not map to/, 'unrepresentable markup fails at construction';
};

subtest 'the markup is sent as given, not escaped' => sub {
    my $res = get(PAGI::Response::HTML->new(content => '<b>&</b>'));
    is $res->content, '<b>&</b>', 'nothing escaped';
};

subtest 'a content type of your own' => sub {
    my $res = get(PAGI::Response::HTML->new(content => '<p/>', content_type => 'text/x-html'));
    is $res->header('content-type'), 'text/x-html; charset=utf-8', 'a text type gets the charset';

    $res = get(PAGI::Response::HTML->new(content => '<p/>', content_type => 'application/xhtml+xml'));
    is $res->header('content-type'), 'application/xhtml+xml', 'another type is sent as given';
};

is(PAGI::Response::HTML->new(content => 0)->body, '0', 'zero is content');

subtest 'the HTML example decodes the name and escapes it in both places' => sub {
    skip_all 'example uses Perl 5.40' if $] < 5.040;
    skip_all 'example uses HTML::Escape' unless eval { require HTML::Escape; 1 };
    my $app = do './examples/response/html.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $page = $client->get('/hello?%6Eame=Zo%C3%AB+%26+%3CAda%3E')->text;
    my $name = "Zo\x{eb} &amp; &lt;Ada&gt;";
    like $page, qr{\Q<title>Hello, $name</title>\E}, 'title';
    like $page, qr{\Q<p>Hello, $name!</p>\E}, 'greeting';
    like $client->get('/hello')->text, qr{<p>Hello, stranger!</p>}, 'missing name';
};

done_testing;

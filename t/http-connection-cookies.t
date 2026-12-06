use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

my $bytes = "\x85\xA0\xC3\xA0\xC9";
for my $type (qw(http websocket sse)) {
    my $scope = { type => $type, headers => [
        ['Cookie', 'theme=first; theme=second; Theme=other; cart=a,b; ignored; empty='],
        ['other', 'absent=1'],
        ['cOOkie', qq(\t theme \t= dark \t; raw=$bytes; encoded=x%2Fy+z; session=a=b==)],
    ] };
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    is $conn->cookies, { theme => 'dark', Theme => 'other', cart => 'a,b',
        empty => '', raw => $bytes, encoded => 'x%2Fy+z', session => 'a=b==' },
        "$type reads every Cookie field in order and preserves values";
    is $conn->cookie('theme'), 'dark', 'last occurrence wins';
    is $conn->cookie('empty'), '', 'present with an empty value';
    is $conn->cookie('missing'), undef, 'absent';
    is $conn->cookies, exact_ref($conn->cookies), 'same parsed hash on repeated reads';
}

my $quoted = PAGI::HTTPConnection->new(scope => { headers => [
    ['cookie', q{a="x\"y"; b="two words"; c=""; d=x\"y; e="x\qy"}],
    ['cookie', 'f="x' . ('\\' x 2) . 'y"'],
] });
is $quoted->cookies, { a => 'x"y', b => 'two words', c => '', d => 'x\"y',
    e => 'x\qy', f => 'x\\y' }, 'quoted values and their escapes';

my $empty = PAGI::HTTPConnection->new(scope => { type => 'http' });
is $empty->cookies, {}, 'no Cookie header';
is $empty->scope, { type => 'http' }, 'cache belongs to the connection';

subtest 'cookie example round trip' => sub {
    skip_all 'example uses Perl 5.40' if $] < 5.040;
    skip_all 'example uses URI::Escape' unless eval { require URI::Escape; 1 };
    require PAGI::Test::Client;
    my $app = do './examples/response/cookie.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->get('/')->text, "Hello, guest! Cookie set.\n", 'first visit sets a cookie';
    is $client->cookie('username'), 'Zo%C3%AB%20%F0%9F%8C%8D', 'client stores its encoded value';
    is $client->get('/')->text, "Hello, Zo\x{eb} \x{1f30d}! Cookie set.\n", 'second visit reads it';
};
done_testing;

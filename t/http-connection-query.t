use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

my $wire = 'tag=one&na%6De=A+B;tag=two%2Bthree&bare&&empty=&eq=a=b&literal=%2G';
for my $type (qw(http websocket sse)) {
    my $scope = { type => $type, query_string => $wire };
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $params = $conn->query_params;
    isa_ok $params, ['Hash::MultiValue'];
    is [$params->flatten], [tag => 'one', name => 'A B', tag => 'two+three',
        bare => '', empty => '', eq => 'a=b', literal => '%2G'], "$type preserves decoded pair order";
    is [$params->get_all('tag')], ['one', 'two+three'], 'all values as a list';
    is $conn->query_param('tag'), 'two+three', 'single lookup reads last occurrence';
    is $conn->query_param('missing'), undef, 'missing value';
    is $conn->query_string, $wire, 'original wire bytes';
    is $scope, { type => $type, query_string => $wire }, 'scope untouched';
}

my $flags = PAGI::HTTPConnection->new(scope => {query_string => 'bare&empty=&zero=0'});
for my $name (qw(bare empty zero missing)) {
    my $present = $name ne 'missing';
    is !!defined($flags->query_param($name)), $present, "defined tests presence of $name";
    is !!exists($flags->query_params->{$name}), $present, "exists tests presence of $name";
}

my $conn = PAGI::HTTPConnection->new(scope => { query_string => '%C3%A0=%C3%A9' });
my $normal = $conn->query_params;
my $strict = $conn->query_params(strict => 1);
my $raw = $conn->query_params(raw => 1);
is $conn->query_param("\x{e0}", strict => 1), "\x{e9}", 'decodes keys and values';
is $conn->query_param("\xC3\xA0", raw => 1), "\xC3\xA9", 'raw reads decoded octets';
is $conn->query_params, exact_ref($normal), 'default cached';
is $conn->query_params(strict => 1), exact_ref($strict), 'strict cached';
is $conn->query_params(raw => 1), exact_ref($raw), 'raw cached';
isnt $strict, exact_ref($normal), 'strict has its own object';
isnt $raw, exact_ref($normal), 'raw has its own object';
like dies { $conn->query_params(unknown => 1) }, qr/Unknown options to query_params: unknown/,
    'unknown option rejected even after caching';

my $bad = PAGI::HTTPConnection->new(scope => { query_string => 'v=%85%A0%C3%A0%C9' });
is $bad->query_param('v'), "\x{fffd}\x{fffd}\x{e0}\x{fffd}", 'invalid UTF-8 replaced';
like dies { $bad->query_param('v', strict => 1) }, qr/UTF-8|malformed/i, 'strict reports invalid UTF-8';
is $bad->query_param('v', raw => 1, strict => 1), "\x85\xA0\xC3\xA0\xC9", 'raw skips UTF-8 decoding';
my $empty = PAGI::HTTPConnection->new(scope => { type => 'http' });
is $empty->query_string, '', 'absent query string is empty';
is [$empty->query_params->flatten], [], 'empty collection';

subtest 'runnable search example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/query-params.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $res = $client->get('/search?q=caf%C3%A9&tag=perl&tag=async');
    is $res->status, 200, 'search example succeeds';
    is $res->json, { q => "caf\x{e9}", tags => ['perl', 'async'] }, 'one search term and all tags';
};

done_testing;

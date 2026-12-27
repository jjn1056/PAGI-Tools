use v5.24;
use warnings;
use Test2::V0;
use PAGI::Headers;

my $bytes = "\x85\xA0\xC3\xA0\xC9";
my $pairs = [
    ['X-Tag', 'first'], ['x-bytes', $bytes], ['x-TAG', 'second'],
    ['x-empty', ''], ['x-zero', '0'], ['x-comma', 'one, two'],
    ['x-same', 'repeat'], ['X-Same', 'repeat'],
];
my $headers = PAGI::Headers->new($pairs);
is $headers->get_all('x-TaG'), ['first', 'second'], 'mixed case matches in received order';
is $headers->get_all('missing'), [], 'no occurrences';
is $headers->get_single('missing'), undef, 'absent';
is $headers->get_single('X-SAME'), undef, 'even identical repeated values are ambiguous';
is $headers->get_single('x-empty'), '', 'one empty field is present';
is $headers->get_single('X-Zero'), '0', 'zero is a value';
is $headers->get_single('x-comma'), 'one, two', 'a comma inside one field stays in its value';
is $headers->get_single('X-BYTES'), $bytes, 'value bytes survive lookup';
is $pairs->[0][0], 'X-Tag', 'building the reader preserves the source';

subtest 'a single field directly from the pairs' => sub {
    for my $key (qw(missing X-Tag X-SAME x-empty X-Zero x-comma X-BYTES)) {
        is([PAGI::Headers->_get_single_from($pairs, $key)], [$headers->get_single($key)], $key);
    }
    is([PAGI::Headers->_get_single_from(undef, 'x')], [undef], 'missing list');
    my $dupes = [['X', ''], ['other', 'a'], ['x', '0']];
    is(PAGI::Headers->_get_single_from($dupes, 'x'), undef, 'an empty first value counts');
    is $dupes, [['X', ''], ['other', 'a'], ['x', '0']], 'source pairs unchanged';
    is(PAGI::Headers->_get_single_from([["\xC9", 'v']], "\xE9"), undef, 'only ASCII folds');
};

$pairs->[0][1] = 'later';
pop @$pairs;
is(PAGI::Headers->_get_single_from($pairs, 'x-same'), 'repeat', 'direct lookup sees the change');
my $values = $headers->get_all('x-tag');
$values->[1] = 'edited';
is $headers->get_all('x-tag'), ['first', 'second'], 'source and result edits leave snapshot intact';
is $headers->get_single('x-same'), undef, 'removing an input pair leaves snapshot intact';

subtest 'outgoing headers keep names, bytes and repeated values' => sub {
    my $src = [['X-Tag', '0'], ['X-Tag', ''], ['x-bin', $bytes]];
    my $copy = PAGI::Headers->as_pairs($src);
    is(PAGI::Headers->as_pairs([]), []);
    is(PAGI::Headers->as_pairs(['X-Tag', '0', 'X-Tag', '', 'x-bin', $bytes]), $src);
    is(PAGI::Headers->as_pairs(PAGI::Headers->new($src)),
        [['x-tag', '0'], ['x-tag', ''], ['x-bin', $bytes]]);
    $src->[0][1] = 'changed';
    $copy->[1][1] = 'changed';
    is [$copy->[0], $src->[1], $copy->[2]],
        [['X-Tag', '0'], ['X-Tag', ''], ['x-bin', $bytes]];
    like dies { PAGI::Headers->as_pairs(['x']) }, qr/name\/value pairs/;
    like dies { PAGI::Headers->as_pairs([['x', 1, 2]]) }, qr/name\/value pairs/;
};

subtest 'Content-Type readers' => sub {
    my $value = ' Multipart/Form-Data ; Boundary="X;Y"; Note="say \"hi\""; TOKEN=Foo ';
    my $h = PAGI::Headers->new([['Content-Type', $value]]);
    is $h->content_type, 'multipart/form-data', 'type and subtype are folded';
    my $params = $h->content_type_parameters;
    is $params, {boundary => 'X;Y', note => 'say "hi"', token => 'Foo'};
    $params->{boundary} = 'edited';
    is $h->content_type_parameters->{boundary}, 'X;Y', 'callers own the result';
    is $h->get_single('content-type'), $value, 'raw header remains available';

    $h = PAGI::Headers->new([['content-type', 'application/json']]);
    is $h->content_type_parameters, {}, 'valid type without parameters';
    $h = PAGI::Headers->new([['content-type', 'text/plain; ; foo = "";']]);
    is $h->content_type_parameters, {foo => ''}, 'empty quoted value and empty parameter slots';

    for my $values ([], [''], ['text'], ['text/plain', 'text/plain'],
        ['text/plain, application/json'], ['text/plain; charset='],
        ['text/plain; x=1; X=2'], ['text/plain; x="abc'], ['text/plain; x="abc"junk'],
        ["text/plain; x=\"a\nb\""]) {
        $h = PAGI::Headers->new([map { ['content-type', $_] } @$values]);
        is $h->content_type, undef, 'unusable field has no type';
        is $h->content_type_parameters, undef, 'unusable field has no parameters';
    }
};
subtest 'scope-only Content-Type example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/connection-content-type.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $reply = $client->get('/', headers => [['Content-Type', 'Text/Plain; Charset=UTF-8']]);
    is $reply->json, {type => 'text/plain', parameters => {charset => 'UTF-8'}};
    is $client->get('/')->json, {type => undef, parameters => undef};
};
done_testing;

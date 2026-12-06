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

$pairs->[0][1] = 'later';
pop @$pairs;
my $values = $headers->get_all('x-tag');
$values->[1] = 'edited';
is $headers->get_all('x-tag'), ['first', 'second'], 'source and result edits leave snapshot intact';
is $headers->get_single('x-same'), undef, 'removing an input pair leaves snapshot intact';
done_testing;

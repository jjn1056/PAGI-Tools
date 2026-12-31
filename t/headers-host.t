use v5.24;
use warnings;
use Test2::V0;
use PAGI::Headers;

my $pairs = [['hOsT', 'Chat.Example.:08443']];
is(PAGI::Headers->valid_host_from($pairs), 'Chat.Example.:08443', 'one Host, original spelling');
is $pairs, [['hOsT', 'Chat.Example.:08443']], 'input is untouched';
push @$pairs, ['HOST', 'Chat.Example.:08443'];
is(PAGI::Headers->valid_host_from($pairs), undef, 'even identical values are ambiguous');
$pairs = [['host', 'replacement.test']];
is(PAGI::Headers->valid_host_from($pairs), 'replacement.test', 'reads the current pairs');

for my $missing (undef, [], [['other', 'ok']], [['host',''], ['Host','ok']]) {
    is(PAGI::Headers->valid_host_from($missing), undef, 'requires a single Host');
}
for my $value ('_a-b.~c', 'localhost', '192.0.2.1:0', '[2001:db8::1]:65535',
               '[::ffff:192.0.2.1]', 'x:000000000080') {
    is(PAGI::Headers->valid_host_from([['Host', $value]]), $value, "valid $value");
}
for my $value ('', 'a..b', 'a,b', 'x@y', 'a ', ' a', 'a/b', '01.2.3.4', '127.1',
               '1.2.3.256', '::1', '[::1%en0]', '[::1]x', '[1:2]', 'a:', 'a:65536',
               'a:80/path', 'a:-1', 'a:00099999', "a\n", "a\0b", "[::1\0x]",
               "a\x85", "a\xA0", "a\xC3\xA0", "a\xC9") {
    is(PAGI::Headers->valid_host_from([['Host', $value]]), undef, 'reject invalid Host');
}
done_testing;

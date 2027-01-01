use v5.24;
use warnings;
use Test2::V0;
use PAGI::Headers;

my $class = 'PAGI::Headers';

subtest 'ordered quoted parameters' => sub {
    is $class->www_authenticate('Bearer'), 'Bearer';
    is $class->www_authenticate('Basic', realm => ''), 'Basic realm=""';
    is $class->www_authenticate('Basic', realm => 'a"b\\c'), q{Basic realm="a\"b\\\\c"};
    is $class->www_authenticate('Bearer', realm => 'notes', error => 'insufficient_scope',
        scope => 'notes:read notes:write'),
        'Bearer realm="notes", error="insufficient_scope", scope="notes:read notes:write"';
    for my $bytes ("\x85", "\xA0", "\xC3\xA0", "\xC9") {
        is $class->www_authenticate('Basic', realm => $bytes), qq{Basic realm="$bytes"};
    }
    my $fields = $class->as_pairs([
        'WWW-Authenticate' => $class->www_authenticate('Basic', realm => 'staff'),
        'WWW-Authenticate' => $class->www_authenticate('Bearer', realm => 'notes'),
    ]);
    is $fields, [
        ['WWW-Authenticate', 'Basic realm="staff"'],
        ['WWW-Authenticate', 'Bearer realm="notes"'],
    ];
};

subtest 'invalid challenges cannot inject fields or ambiguous parameters' => sub {
    for my $args ([], [undef], ['Bad Scheme'], ['Bearer', 'bad=name' => 'x'],
                  ['Basic', 'realm'], ['Basic', realm => 'a', Realm => 'b']) {
        ok dies { $class->www_authenticate(@$args) };
    }
    for my $value (undef, [], "\r", "\n", "x\r\nAnother: value", "\0", "\x7f", "\x{100}") {
        ok dies { $class->www_authenticate('Bearer', realm => $value) };
    }
};

done_testing;

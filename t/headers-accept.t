use v5.24;
use warnings;
use Test2::V0;
use PAGI::Headers;

sub accepts_fields { PAGI::Headers->new([map { ['accept', $_] } @_]) }

my ($html, $json) = ('text/html; charset=utf-8', 'application/json');

subtest 'each call chooses among the offers in this call' => sub {
    my $any = accepts_fields('*/*');
    is $any->preferred_type(), undef;
    is $any->preferred_type('json', 'text/*', '*/*'), undef;
    is $any->preferred_type($html, $json), $html;
    is $any->preferred_type($json, $html), $json;
    is(accepts_fields()->preferred_type($html), $html, 'absent');
    is(accepts_fields('')->preferred_type($html), undef, 'empty');
    is(accepts_fields('text/html, application/json')->preferred_type($json, $html), $json);
    is(accepts_fields('*/*, application/json')->preferred_type($html, $json), $json);
};

subtest 'the most specific range supplies the weight, even when zero' => sub {
    is(accepts_fields('text/html;q=0 ', '*/*')->preferred_type($html, $json), $json);
    is(accepts_fields('text/*;q=0, */*')->preferred_type($html), undef);
    is(accepts_fields('text/*;q=0.8, text/html;q=0.4')->preferred_type($html, 'text/plain'), 'text/plain');
    is(accepts_fields('application/json;q=0.2, application/json;q=0.8, text/html;q=0.6')
        ->preferred_type($html, $json), $json);
    is(accepts_fields('text/html;Q=0;CHARSET="UTF-8", text/*')->preferred_type($html), undef);
    is(accepts_fields('text/html;charset=utf-8;q=0, text/html')->preferred_type($html, 'text/html'), 'text/html');
};

subtest 'parameters constrain the offer and preserve the winning spelling' => sub {
    my $card = 'Text/VCard; Version=3.0';
    is(accepts_fields('text/vcard;version="3.0"')
        ->preferred_type('text/vcard', 'text/vcard;version=4.0', $card), $card);
    my $quoted = 'text/plain;note="a\",b;c"';
    is(accepts_fields($quoted)->preferred_type('text/plain', $quoted), $quoted);
    is(accepts_fields("$quoted;q=0.4, image/png")->preferred_type($quoted, 'image/png'), 'image/png');
    is(accepts_fields('text/plain;note=A')->preferred_type('text/plain;note=a'), undef);
    is(accepts_fields('application/json')->preferred_type('application/problem+json'), undef);
    is(accepts_fields('text/html; charset=utf-8, application/json')->preferred_type($json, $html), $html);
};

subtest 'discard a malformed range without losing its neighbors' => sub {
    for my $bad ('text/html q=1', 'text/html;q=oops', 'text/html;q=1.1', 'text/html;q=0.9999',
                 'text/html;q =1', 'text/html;q= 1', 'text/html;charset =utf-8',
                 'text/html;q=0.7;q=1', 'text/html;q="1"', 'text/html;note="unfinished', '*/html') {
        is(accepts_fields($bad)->preferred_type($html), undef, $bad);
        is(accepts_fields("$bad, application/json;q=0.2")->preferred_type($html, $json), $json);
    }
    my $broken = 'application/xml;x="unfinished, text/html; charset="utf-8"';
    is(accepts_fields($broken)->preferred_type($html), $html, 'a quoted neighbor still matches');
    is(accepts_fields("*/*, $broken;q=0")->preferred_type($html, $json), $json,
        'a malformed quote cannot hide a later veto');
    is(accepts_fields('text/plain;note="a, */*, b" junk')->preferred_type($json), undef,
        'trailing junk cannot turn quoted data into a wildcard');
    my $quoted = 'text/plain;note="a, */*, b"';
    is(accepts_fields('text/xml;x="unfinished, ' . $quoted)->preferred_type($json, $quoted),
        $quoted, 'quoted commas in a valid neighbor stay inside its parameter');
    is(accepts_fields('text/html; q=0 , */*')->preferred_type($html, $json), $json,
        'whitespace around the whole weight is fine');
    is(accepts_fields('text/html;q=0.001')->preferred_type($html), $html);
};

subtest 'RFC 9110 section 12.5.1' => sub {
    my $r = accepts_fields('text/*;q=0.3, text/plain;q=0.7, text/plain;format=flowed, '
        . 'text/plain;format=fixed;q=0.4, */*;q=0.5');
    my ($plain, $flow, $fixed) = qw(text/plain text/plain;format=flowed text/plain;format=fixed);
    is $r->preferred_type($plain, $flow, $fixed), $flow;
    is $r->preferred_type($fixed, 'image/jpeg'), 'image/jpeg';
    is $r->preferred_type('image/jpeg', $plain), $plain;
    my $control = accepts_fields(@{$r->get_all('accept')}, 'application/json;q=0.8');
    is $control->preferred_type($plain, $json), $json;
    is $control->preferred_type($json, $flow), $flow;
};

done_testing;

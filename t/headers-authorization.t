use v5.24;
use warnings;
use Test2::V0;
use MIME::Base64 qw(encode_base64);
use PAGI::Headers;

sub fields {
    return PAGI::Headers->new([map { ['Authorization', $_] } @_]);
}

subtest 'filter out unrelated credentials before decoding' => sub {
    my $wrong = fields('Basic abc');
    ok $wrong->authorization->is_basic;
    ok $wrong->authorization('Basic')->is_malformed;
    for my $field (fields()->authorization, $wrong->authorization('Bearer'),
                   fields('Bearer')->authorization('basic')) {
        isa_ok $field, ['PAGI::Headers::Authorization'];
        ok !$field->has_credentials && !$field->is_malformed;
        is [$field->scheme, $field->token, $field->username, $field->password], [(undef) x 4];
    }
    my $other = fields('Digest anything')->authorization;
    is $other->scheme, 'digest';
    ok !$other->is_malformed && !$other->has_credentials;
    is fields('Basic Og==')->bearer_token, undef;
    is fields('Bearer 0')->basic_auth, undef;
};

subtest 'duplicates are malformed before filtering' => sub {
    for my $values (['Bearer 0','Basic Og=='], ['Basic Og==','Bearer 0'],
                    ['Bearer 0','Bearer 0'], ['Basic Og==','Basic Og==']) {
        my $h = PAGI::Headers->new([['Authorization', $values->[0]], ['authorization', $values->[1]]]);
        for my $field ($h->authorization, $h->authorization('Bearer'), $h->authorization('Basic')) {
            ok $field->is_malformed && !$field->has_credentials;
            is $field->scheme, undef;
        }
        is $h->bearer_token, undef;
        is $h->basic_auth, undef;
    }
    for my $bad ('', '  ', '@bad token', 'Be@rer token', 'Basic: abc') {
        for my $field (fields($bad)->authorization, fields($bad)->authorization('Bearer')) {
            ok $field->is_malformed;
            is $field->scheme, undef;
        }
    }
};

subtest 'a complete Bearer token preserves its bytes and case' => sub {
    my $b = fields(" \tbEaReR  AbC._-~+/==\t")->authorization('BEARER');
    ok $b->is_bearer && $b->has_credentials && !$b->is_malformed;
    is $b->token, 'AbC._-~+/==';
    is fields('Bearer 0')->bearer_token, '0';
    for my $bad ('Bearer', "Bearer\ta", 'Bearer x y', 'Bearer =', 'Bearer x=y', "Bearer a\n") {
        my $field = fields($bad)->authorization;
        ok $field->is_bearer && $field->is_malformed && !$field->has_credentials;
        is fields($bad)->bearer_token, undef;
    }
};

subtest 'Basic requires strict base64 and splits on the first colon' => sub {
    my $basic = fields("\tBasIC  dTpwOnE= ")->basic_auth;
    ok $basic->is_basic && $basic->has_credentials && !$basic->is_malformed;
    is [$basic->username, $basic->password], ['u', 'p:q'];
    is $basic->token, undef;
    my $empty = fields('Basic Og==')->basic_auth;
    is [$empty->username, $empty->password], ['', ''];
    for my $bad ('Basic', "Basic\tOg==", 'Basic !!!!', 'Basic Zg=', 'Basic Og===',
                 'Basic dXNlcg==', 'Basic dQA6cA==', 'Basic dTpw!!!!') {
        my $field = fields($bad)->authorization;
        ok $field->is_basic && $field->is_malformed && !$field->has_credentials;
        is fields($bad)->basic_auth, undef;
    }
    for my $bytes ("\x85", "\xA0", "\xC3\xA0", "\xC9") {
        my $encoded = encode_base64("u:$bytes", '');
        is fields("Basic $encoded")->basic_auth->password, $bytes;
        ok fields("Bearer token$bytes")->authorization->is_malformed;
        ok fields("Bearer$bytes" . 'token')->authorization->is_malformed;
    }
};

done_testing;

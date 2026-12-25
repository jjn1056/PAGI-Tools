use v5.24;
use warnings;
use Test2::V0;
use PAGI::Headers;

sub fields {
    my $name = shift;
    return PAGI::Headers->new([map { [$name, $_] } @_]);
}

subtest 'language ranges match whole subtags' => sub {
    my $name = 'Accept-Language';
    my $any = fields($name);
    is $any->preferred_language(), undef;
    is $any->preferred_language(qw(* en_US fr en)), 'fr';
    is $any->preferred_language(qw(en fr)), 'en';
    is(fields($name, '')->preferred_language('en'), undef, 'empty is different from missing');
    is(fields($name, 'FR')->preferred_language(qw(en fr-CA)), 'fr-CA');
    is(fields($name, 'de-DE')->preferred_language('de-DE-1996'), 'de-DE-1996');
    is(fields($name, 'en')->preferred_language('eng'), undef, 'no partial subtag');
    is(fields($name, 'zh-Hant')->preferred_language(qw(zh-Hans zh-Hant-TW)), 'zh-Hant-TW');
};

subtest 'a regional preference can fall back to a parent tag' => sub {
    my $name = 'Accept-Language';
    my $ca = fields($name, 'fr-CA');
    is $ca->preferred_language(qw(fr en)), 'fr';
    is $ca->preferred_language(qw(fr-FR en)), undef, 'a previous fallback cannot match a sibling';
    is $ca->preferred_language(qw(fr fr-CA)), 'fr-CA', 'the requested variant wins';
    is(fields($name, 'fr-CA, en;q=0.8')->preferred_language(qw(en Fr)), 'Fr');
    is(fields($name, 'fr-CA, fr;q=0.2, en;q=0.8')->preferred_language(qw(fr en)), 'en');
    is(fields($name, 'fr-CA, fr;q=0, en;q=0.8')->preferred_language(qw(fr en)), 'en');
    is(fields($name, 'fr-CA;q=0.000')->preferred_language('fr'), undef);
    is(fields($name, 'fr-CA;q=0.3, fr-BE, en;q=0.8')->preferred_language(qw(fr en)), 'fr');
    is(fields($name, 'zh-Hant-TW')->preferred_language(qw(zh zh-Hans zh-Hant)), 'zh-Hant');
    is(fields($name, 'fr-*, fr-, fr-invalidtag')->preferred_language('fr'), undef);
};

subtest 'each language gets the weight of its most specific range' => sub {
    my $name = 'Accept-Language';
    my $h = fields($name, 'fr; q=0.7, *;q=0.1', 'FR-ca;Q=0, en;q=0.4');
    is $h->preferred_language('fr-CA'), undef;
    is(fields($name, 'fr;q=0.000, *')->preferred_language('fr-CA'), undef, 'decimal zero excludes');
    is $h->preferred_language(qw(fr-CA en fr-FR)), 'fr-FR';
    is $h->preferred_language(qw(it fr-CA en)), 'en';
    is $h->preferred_language(qw(fr-CH fr)), 'fr-CH', 'offer order breaks a tie';
    is $h->preferred_language(qw(fr fr-CH)), 'fr';
    is(fields($name, 'fr;q=0, fr-CA, *')->preferred_language(qw(en fr fr-CA)), 'fr-CA');
    is(fields($name, 'fr-CA;q=0.1, fr, en;q=0.4')->preferred_language(qw(fr-CA en)), 'en');
    is(fields($name, 'en;q=oops, *-CA, fr;q=0.5')->preferred_language(qw(en en-CA fr)), 'fr');
    is(fields($name, 'en, de')->preferred_language(qw(de en)), 'de');
};

subtest 'content coding and the unencoded representation' => sub {
    my $name = 'Accept-Encoding';
    my $any = fields($name);
    is $any->preferred_encoding(), undef;
    is $any->preferred_encoding(qw(gzip identity)), 'identity', 'no field favors plain bytes';
    is $any->preferred_encoding(qw(br gzip)), 'br', 'all codings acceptable if absent';
    is $any->preferred_encoding('*'), undef;
    my $empty = fields($name, '');
    is $empty->preferred_encoding('gzip'), undef;
    is $empty->preferred_encoding(qw(gzip Identity)), 'Identity';
    is(fields($name, 'br')->preferred_encoding(qw(gzip identity)), 'identity');
    is(fields($name, 'br')->preferred_encoding('gzip'), undef);
    is(fields($name, 'gzip;q=0.1')->preferred_encoding(qw(identity gzip)), 'gzip',
        'implicit identity is a fallback');
    is(fields($name, 'gzip;q=0.3, identity;q=0.8')->preferred_encoding(qw(gzip identity)), 'identity');
    is(fields($name, 'identity;q=0, br')->preferred_encoding(qw(gzip identity)), undef);
    is(fields($name, '*;q=0')->preferred_encoding(qw(gzip identity)), undef);
    is(fields($name, '*;q=0, identity')->preferred_encoding(qw(gzip identity)), 'identity');
    is(fields($name, '*;q=0, gzip')->preferred_encoding(qw(br gzip identity)), 'gzip');
    is(fields($name, '*', 'gzip;Q=0.000')->preferred_encoding(qw(gzip br)), 'br');
};

subtest 'all coding fields participate and each call supplies its own offers' => sub {
    my $h = fields('Accept-Encoding', 'br; q=0.7, gzip;q=0.9', 'GZIP;q=0.7, bad;q=1.1');
    is $h->preferred_encoding(qw(* bad)), undef;
    is $h->preferred_encoding(qw(br gzip)), 'br', 'last valid weight for gzip ties br';
    is $h->preferred_encoding(qw(GZip br)), 'GZip';
    is $h->preferred_encoding('identity'), 'identity';
    is(fields('Accept-Encoding', 'gzip;q=oops, br; Q=0.1')->preferred_encoding(qw(gzip br)), 'br');
};
done_testing;

package PAGI::Headers;

use v5.24;
use warnings;
use Carp ();
use Scalar::Util ();
use Socket qw(AF_INET6 inet_pton);
use PAGI::Utils ();

# Report malformed headers at the caller that supplied them.
our @CARP_NOT = qw(PAGI::WebSocket PAGI::SSE PAGI::Response PAGI::Exception::HTTP);

sub new {
    my ($class, $pairs) = @_;
    my @pairs = map { [($_->[0] =~ tr/A-Z/a-z/r), $_->[1]] } @{ $pairs // [] };
    return bless { pairs => \@pairs }, $class;
}

sub to_pairs { return [map { [@$_] } @{ $_[0]{pairs} }] }

sub as_pairs {
    my ($class, $headers) = @_;
    $headers = $headers->to_pairs
        if Scalar::Util::blessed($headers) && $headers->isa('PAGI::Headers');
    Carp::croak('headers must be a list of pairs or a flat list')
        unless ref($headers) eq 'ARRAY';

    my @items = @$headers;
    my $nested = ref($items[0]) eq 'ARRAY';
    my @pairs;
    while (@items) {
        my $pair = $nested ? shift @items : [splice @items, 0, 2];
        Carp::croak('headers require name/value pairs')
            unless ref($pair) eq 'ARRAY' && @$pair == 2;
        push @pairs, [$pair->[0], PAGI::Utils::_string_value($pair->[1])];
    }
    return \@pairs;
}

sub get_all {
    my ($self, $name) = @_;
    my $key = $name =~ tr/A-Z/a-z/r;
    return [map { $_->[1] } grep { $_->[0] eq $key } @{ $self->{pairs} }];
}

sub get_single {
    my ($self, $name) = @_;
    my $values = $self->get_all($name);
    return @$values == 1 ? $values->[0] : undef;
}

# Middleware that needs just one field can read the current pairs without
# copying them. A second matching pair makes even an empty value ambiguous.
sub _get_single_from {
    my ($class, $pairs, $name) = @_;
    $name =~ tr/A-Z/a-z/ if $name =~ /[A-Z]/;
    my $length = length $name;
    my $match;
    for my $pair (@{ $pairs // [] }) {
        next unless length($pair->[0]) == $length;
        next unless ($pair->[0] =~ tr/A-Z/a-z/r) eq $name;
        return undef if $match;
        $match = $pair;
    }
    return $match ? $match->[1] : undef;
}

sub valid_host_from {
    my ($class, $pairs) = @_;
    return $class->_valid_host_value($class->_get_single_from($pairs, 'host'));
}

# Check the authority without normalizing it. An allowlist may distinguish
# a bare name from the same name with an explicit port.
sub _valid_host_value {
    my ($class, $value) = @_;
    return undef unless defined $value && !ref($value);
    my ($host, $port) = $value =~ /\A(\[[0-9a-fA-F:.]+\]|[A-Za-z0-9_.~-]+)(?::([0-9]+))?\z/;
    return undef unless defined $host;
    if (defined $port) {
        $port =~ s/\A0+//;
        return undef if length($port) > 5 || (length($port) == 5 && $port gt '65535');
    }
    if ($host =~ /\A\[(.+)\]\z/) {
        return undef unless defined inet_pton(AF_INET6, $1);
    } elsif ($host =~ /\A[0-9.]+\z/) {
        my @octets = split /\./, $host, -1;
        return undef unless @octets == 4;
        for my $octet (@octets) {
            return undef unless $octet =~ /\A(?:0|[1-9][0-9]{0,2})\z/ && $octet <= 255;
        }
    } else {
        return undef if $host =~ /\A\.|\.\./;
    }
    return $value;
}

# HTTP::Date also understands non-HTTP dates. Only admit the three wire
# formats in RFC 9110 5.6.7. The asctime form has no explicit time zone.
my $day = qr/(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)/;
my $month = qr/(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)/;
my $clock = qr/\d\d:\d\d:\d\d/a;
my $imf = qr/$day, \d\d $month \d{4} $clock GMT/a;
my $rfc850 = qr/(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), \d\d-$month-\d\d $clock GMT/a;
my $asctime = qr/$day $month [ \d]\d $clock \d{4}/a;

sub _http_date {
    my ($date) = @_;
    return unless defined $date && $date =~ /\A[ \t]*($imf|$rfc850|$asctime)[ \t]*\z/;
    my $wire = $1;
    require HTTP::Date;
    return HTTP::Date::str2time($wire, 'GMT');
}

# If-None-Match decides alone, even when it doesn't parse (RFC 9110 13.1).
my $opaque = qr/"[\x21\x23-\x7e\x80-\xff]*"/;
sub not_modified {
    my ($self, %current) = @_;
    my $fields = $self->get_all('if-none-match');
    if (@$fields) {
        my $list = join ',', @$fields;
        return 1 if $list =~ /\A[ \t]*\*[ \t]*\z/;
        my $etag = $current{etag};
        return 0 unless defined $etag && $etag =~ m{\A[ \t]*(?:W/)?($opaque)[ \t]*\z};
        my $wanted = $1;
        # A comma inside a tag is data. Read the whole list before accepting
        # a match, ignoring the optional W/ on either side.
        my $match = 0;
        $list .= ',';
        while ($list =~ m{\G[ \t]*(?:(?:W/)?($opaque)[ \t]*)?,}gc) {
            $match = 1 if defined $1 && $1 eq $wanted;
        }
        return $match && pos($list) == length $list;
    }
    my $since = _http_date($self->get_single('if-modified-since')) // return 0;
    my $modified = _http_date($current{last_modified}) // return 0;
    return $modified <= $since;
}

my $token = qr/[!#\$%&'*+.^_`|~0-9A-Za-z-]+/;
# Quoted text excludes the quote and backslash. Either can appear escaped.
my $quoted_text = qr/[\t\x20-\x21\x23-\x5b\x5d-\x7e\x80-\xff]/;
my $quoted_pair = qr/\\[\t\x20-\x7e\x80-\xff]/;
my $quoted_content = qr/(?:$quoted_text++|$quoted_pair)*+/;

my $media_type = qr{$token/$token};

sub authorization {
    my ($self, $wanted) = @_;
    require PAGI::Headers::Authorization;
    my $class = 'PAGI::Headers::Authorization';
    my $fields = $self->get_all('authorization');
    return $class->_new unless @$fields;
    return $class->_new(malformed => 1) unless @$fields == 1;

    # Count fields before filtering, but ignore an unrelated scheme before
    # decoding it. A Bearer-only app need not understand a Basic password.
    my ($scheme, $rest) = $fields->[0] =~ /\A[ \t]*($token)(?=[ \t]|\z)(.*)\z/s;
    return $class->_new(malformed => 1) unless defined $scheme;
    $scheme =~ tr/A-Z/a-z/;
    return $class->_new if defined $wanted && $scheme ne ($wanted =~ tr/A-Z/a-z/r);

    if ($scheme eq 'bearer') {
        return $class->_new(scheme => $scheme, token => $1)
            if $rest =~ m{\A +([A-Za-z0-9._~+/-]+=*)[ \t]*\z};
    } elsif ($scheme eq 'basic') {
        # The decoder tolerates garbage, so check the alphabet and padding first.
        my ($encoded) = $rest =~ m{\A +([A-Za-z0-9+/]+={0,2})[ \t]*\z};
        if (defined $encoded && length($encoded) % 4 == 0) {
            require MIME::Base64;
            my $bytes = MIME::Base64::decode_base64($encoded);
            my ($username, $password) = split /:/, $bytes, 2;
            return $class->_new(scheme => $scheme, username => $username, password => $password)
                if defined $password && $bytes !~ /[\x00-\x1f\x7f]/;
        }
    } else {
        return $class->_new(scheme => $scheme);
    }
    return $class->_new(scheme => $scheme, malformed => 1);
}

sub bearer_token { $_[0]->authorization('Bearer')->token }

sub basic_auth {
    my $field = $_[0]->authorization('Basic');
    return $field->has_credentials ? $field : undef;
}

sub www_authenticate {
    my ($class, $scheme, @params) = @_;
    Carp::croak('www_authenticate requires an HTTP authentication scheme')
        unless defined $scheme && !ref($scheme) && $scheme =~ /\A$token\z/;
    Carp::croak('www_authenticate requires parameter pairs') if @params % 2;

    my (%seen, @parts);
    while (@params) {
        my ($name, $value) = splice @params, 0, 2;
        Carp::croak('Invalid challenge parameter name')
            unless defined $name && !ref($name) && $name =~ /\A$token\z/;
        Carp::croak('Repeated challenge parameter') if $seen{$name =~ tr/A-Z/a-z/r}++;
        Carp::croak('Invalid challenge parameter value')
            unless defined $value && !ref($value) && $value =~ /\A[\t\x20-\x7e\x80-\xff]*\z/;
        $value =~ s/(["\\])/\\$1/g;
        push @parts, $name . '="' . $value . '"';
    }
    return @parts ? $scheme . ' ' . join(', ', @parts) : $scheme;
}

sub _parse_field {
    my ($field, $leading, $accept) = @_;
    return unless defined $field;
    return unless $field =~ m{\A[ \t]*($leading)[ \t]*}gc;
    my $type = $1 =~ tr/A-Z/a-z/r;
    my $equals = $accept ? qr/=/ : qr/[ \t]*=[ \t]*/;
    my %params;
    while ($field =~ /\G;[ \t]*/gc) {
        next if $field =~ /\G(?=;|\z)/;
        return unless $field =~ /\G($token)$equals/gc;
        my $name = $1 =~ tr/A-Z/a-z/r;
        return if exists $params{$name};
        if ($field =~ /\G($token)[ \t]*/gc) {
            $params{$name} = $1;
        } elsif ($field =~ /\G"($quoted_content)"[ \t]*/gc) {
            return if $accept && $name eq 'q';  # a weight is an unquoted number
            ($params{$name} = $1) =~ s/\\(.)/$1/gs;
        } else {
            return;
        }
    }
    return unless pos($field) == length($field);
    return ($type, \%params);
}

sub content_type {
    my ($type) = _parse_field($_[0]->get_single('content-type'), $media_type);
    return $type;
}

sub content_type_parameters {
    my (undef, $parameters) = _parse_field($_[0]->get_single('content-type'), $media_type);
    return $parameters;
}

sub content_disposition_parameters {
    my (undef, $parameters) = _parse_field($_[0]->get_single('content-disposition'), $token);
    return $parameters;
}

sub _specificity {
    my ($left, $right) = @_;
    return $left->{rank} <=> $right->{rank}
        || keys(%{$left->{params}}) <=> keys(%{$right->{params}});
}

my $quoted_value = qr/"$quoted_content"(?=[ \t]*[,;])/;
# Keep commas inside a quoted value even if junk follows it, unless
# the apparent closing quote starts the next range's valid value.
my $bad_value = qr/"$quoted_content(?!$quoted_value)"/;
my $qvalue = qr/(?:0(?:\.[0-9]{0,3})?|1(?:\.0{0,3})?)/;

sub _accept_ranges {
    my ($self) = @_;
    my @fields = @{$self->get_all('accept')};
    my @ranges;
    for my $field (@fields ? @fields : '*/*') {
        # Quoted commas are data. Leave a lone quote for _parse_field to
        # reject so a malformed range doesn't swallow the next one.
        my $list = "$field,";
        while ($list =~ /\G((?:[^",]++|$quoted_value|$bad_value|")*+),/gc) {
            my ($type, $params) = _parse_field($1, $media_type, 1);
            next unless defined $type;
            my $q = delete($params->{q}) // 1;
            next unless $q =~ /\A$qvalue\z/;
            my $rank = $type eq '*/*' ? 0 : $type =~ m{\A[^*]+/\*\z} ? 1 : 2;
            next if $rank == 2 && $type =~ /\*/;
            $params->{charset} =~ tr/A-Z/a-z/ if exists $params->{charset};
            push @ranges, {type => $type, params => $params, rank => $rank, q => $q};
        }
    }
    # The first matching range supplies an offer's weight, even if it's zero.
    return [sort { _specificity($b, $a) || $b->{q} <=> $a->{q} } @ranges];
}

sub _match_offer {
    my ($ranges, $offer) = @_;
    my ($type, $params) = _parse_field($offer, $media_type);
    return unless defined $type && $type !~ /\*/;
    $params->{charset} =~ tr/A-Z/a-z/ if exists $params->{charset};
    my ($major) = split m{/}, $type;
    for my $range (@$ranges) {
        my $want = $range->{type};
        next unless $want eq $type || $want eq "$major/*" || $want eq '*/*';
        my $required = $range->{params};
        next if grep { !exists $params->{$_} || $params->{$_} ne $required->{$_} } keys %$required;
        return $range;
    }
    return;
}

sub preferred_type {
    my ($self, @offers) = @_;
    my $ranges = $self->{accept} //= $self->_accept_ranges;
    my ($winner, $best);
    for my $offer (@offers) {
        my $match = _match_offer($ranges, $offer) or next;
        next unless $match->{q} > 0;
        # Across offers, quality comes first. A tie keeps the earlier offer.
        next if $best && ($match->{q} <=> $best->{q} || _specificity($match, $best)) <= 0;
        ($winner, $best) = ($offer, $match);
    }
    return $winner;
}

# Language ranges and content codings have only a token and an optional weight.
sub _weights {
    my ($self, $name) = @_;
    return $self->{$name} if exists $self->{$name};
    my $fields = $self->get_all($name);
    my %weights;
    for my $field (@$fields) {
        for (split /,/, $field) {
            next unless /\A[ \t]*($token)[ \t]*(?:;[ \t]*[Qq]=($qvalue)[ \t]*)?\z/;
            $weights{lc $1} = $2 // 1;
        }
    }
    # An absent header and an explicitly empty field have different defaults.
    return $self->{$name} = @$fields ? \%weights : undef;
}

my $language_tag = qr/\A[a-z]{1,8}(?:-[a-z0-9]{1,8})*\z/iaa;

sub _match_language {
    my ($weights, $tag) = @_;
    # Try fr-CA before fr. An explicit zero ends the search too.
    my @parts = split /-/, $tag;
    my $depth = @parts;
    while (@parts) {
        my $q = $weights->{join '-', @parts};
        return ($q, scalar @parts) if defined $q;
        pop @parts;
    }

    # A request for fr-CA can use an offer of fr. Don't add fr to the
    # client's ranges or it would also match an offer of fr-FR.
    my $fallback = 0;
    for my $range (keys %$weights) {
        next unless index($range, "$tag-") == 0 && $range =~ $language_tag;
        $fallback = $weights->{$range} if $weights->{$range} > $fallback;
    }
    return ($fallback, $depth) if $fallback > 0;
    return ($weights->{'*'} // 0, 0);
}

sub preferred_language {
    my ($self, @offers) = @_;
    my $weights = $self->_weights('accept-language');
    my ($winner, $best, $depth) = (undef, 0, 0);
    for my $offer (@offers) {
        next unless $offer =~ $language_tag;
        return $offer unless $weights;
        my ($q, $matched) = _match_language($weights, lc $offer);
        next if $q == 0 || $q < $best;
        next if $q == $best && $matched <= $depth;
        ($winner, $best, $depth) = ($offer, $q, $matched);
    }
    return $winner;
}

sub preferred_encoding {
    my $self = shift;
    my @offers = grep { /\A$token\z/ && $_ ne '*' } @_;
    my $weights = $self->_weights('accept-encoding');
    # Without a field, any coding is acceptable. Prefer plain bytes.
    unless ($weights) {
        my ($plain) = grep { lc $_ eq 'identity' } @offers;
        return $plain // $offers[0];
    }

    my ($winner, $plain);
    my $best = 0;
    for my $offer (@offers) {
        my $name = lc $offer;
        if ($name eq 'identity' && !exists $weights->{identity}) {
            $plain //= $offer if ($weights->{'*'} // 1) > 0;
            next;
        }
        my $q = $weights->{$name} // $weights->{'*'} // 0;
        next unless $q > $best;
        ($winner, $best) = ($offer, $q);
    }
    return $winner // $plain;
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Headers - Read HTTP header fields from PAGI name/value pairs

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Headers;

    my $headers = PAGI::Headers->new([
        ['X-Request-ID', 'orders-42'],
        ['Set-Cookie', 'theme=dark'],
        ['Set-Cookie', 'lang=en'],
    ]);
    my $id      = $headers->get_single('x-request-id');
    my $cookies = $headers->get_all('set-cookie');  # ['theme=dark', 'lang=en']

=head1 DESCRIPTION

C<PAGI::Headers> is a read-only snapshot. Requests, multipart parts,
uploads and L<PAGI::Test::Response> give you one through C<headers>.
Use C<get_single> when you expect exactly one value and C<get_all> when
you want every occurrence in order.

You can also build a set of response headers once and pass it to several
responses. Each response gets its own copy. See L<PAGI::Response> and
F<examples/websocket/echo-room/lib/EchoRoom/App.pm>.

=head1 METHODS

=head2 new

Takes an arrayref of C<[name, value]> pairs and makes a read-only snapshot.
Names match case-insensitively in ASCII. Values are bytes and keep their
original order within each field name. Changes to the source pairs after
construction leave the snapshot intact.

=head2 to_pairs

Returns a fresh arrayref of pairs in the original order, with lowercase
names. Changing the returned pairs leaves the headers intact.

=head2 as_pairs

    my $pairs = PAGI::Headers->as_pairs(['x-tag' => 'a', 'x-tag' => 'b']);
    # [['x-tag', 'a'], ['x-tag', 'b']]

L<PAGI::Response>, L<PAGI::Exception::HTTP>, L<PAGI::WebSocket> C<accept>
and L<PAGI::SSE> C<start> use this method for their C<headers> argument.
Pass an arrayref of pairs, a flat arrayref of alternating names and values,
or a C<PAGI::Headers> object. You get a fresh arrayref of pairs in the
same order, including repeated fields. Array input keeps its spelling.
A header object supplies lowercase names. C<PAGI::Response> lowercases
names from all three forms.

Values that overload stringification are converted to strings. Supply
byte values as you would for C<$send>. An incomplete pair raises an
exception before sending. The sender checks field names and bytes.

=head2 get_all

Returns a fresh arrayref with every value for the given name, or an empty
arrayref for an absent field. Each occurrence contributes one value,
including any commas in that value.

=head2 get_single

Returns the value when the field occurs exactly once and C<undef> when
it is absent or repeated. A single empty field returns the empty string.
Use C<defined> when the distinction matters.

=head2 authorization

    my $field = $headers->authorization('Bearer');
    my $any   = $headers->authorization;

Return a L<PAGI::Headers::Authorization> object for one Authorization
field. A missing field has no credentials. Multiple fields are malformed,
even if identical. A scheme argument ignores a different identifiable
scheme before decoding, so C<Basic abc> is malformed for a Basic backend
but irrelevant to a Bearer backend. Omit the argument to handle both.

Scheme names are ASCII case-insensitive. Basic and Bearer require one or
more spaces before the credential. Basic uses Base64 and must decode to a
username and password separated by a colon, without control characters.
The application owns credential verification.

=head2 bearer_token

Return the Bearer token or C<undef> for missing, unrelated or malformed
input. Use C<defined> since C<0> is a token. Use C<authorization('Bearer')>
to distinguish absence from malformed input.

=head2 basic_auth

Return a L<PAGI::Headers::Authorization> with C<username> and C<password>
when Basic credentials can be read, otherwise C<undef>.

=head2 www_authenticate

    my $headers = [
        ['WWW-Authenticate', PAGI::Headers->www_authenticate('Basic', realm => 'staff')],
        ['WWW-Authenticate', PAGI::Headers->www_authenticate('Bearer', realm => 'notes')],
    ];

This class method formats one challenge. It quotes each parameter value,
escaping quotes and backslashes, and preserves the order supplied. Names
must be HTTP tokens and unique within the challenge, ignoring case.
Values must be header bytes without control characters other than tab.
Supply a raw field value for schemes requiring a different format.

=head2 valid_host_from

    my $host = PAGI::Headers->valid_host_from($scope->{headers});

Read the current header pairs without making a headers object. Return the
original value of a single valid Host field, including its spelling and any
explicit port. A missing, repeated or malformed Host returns C<undef>.

The host can be a name with nonempty ASCII labels (letters, digits,
underscore, hyphen and tilde) and an optional final dot, a dotted decimal
IPv4 address or a bracketed IPv6 address. A port must be decimal and in
the range 0 to 65535. This checks syntax only. Use
L<PAGI::Middleware::TrustedHosts> to restrict which hosts may reach an app.

=head2 not_modified

    my $same = $headers->not_modified(
        etag          => '"menu-7"',
        last_modified => 'Sun, 06 Nov 1994 08:49:37 GMT',
    );

Call this on the request headers once you have selected an existing
representation for a GET or HEAD. Supply either or both of its current
response header values, including the quotes around an ETag. A true
result means you can send C<304 Not Modified>.

C<If-None-Match> takes precedence over C<If-Modified-Since>. A lone
C<*> matches any existing representation, even one without an ETag.
See L<PAGI::Middleware::ConditionalGet/CONDITIONS> for the matching rules.

Headers alone cannot tell which method the client used.
L<PAGI::Request/not_modified> checks the method for you.

=head2 preferred_type

    my $headers = PAGI::Headers->new([
        ['Accept' => 'text/html;q=0'],
        ['Accept' => '*/*'],
    ]);
    my $type = $headers->preferred_type('text/html', 'application/json');
    # application/json

Offer concrete media types in server preference order. You get the
winning string as you supplied it, including parameters, or C<undef>
when nothing matches. Shortcuts and wildcards in the offers are skipped.

All Accept fields participate. With no Accept field the first offer wins.
An empty field alone gives no match. Malformed ranges and invalid weights
are ignored. The reader remembers the parsed ranges for later calls.

For each offer, an exact match takes precedence over C<text/*>, which
outranks C<*/*>. Required parameters must match. More matching parameters
take precedence within a rank, then the higher weight wins. Type, subtype,
parameter names and charset values ignore ASCII case. Other values keep
their case. A zero weight excludes the offer even if a wildcard allows it.

Among acceptable offers the highest weight wins, then the most specific
match, then the first offer. See L<PAGI::Request/preferred_type> and
L<RFC 9110 section 12.5.1|https://www.rfc-editor.org/rfc/rfc9110.html#section-12.5.1>.

=head2 preferred_language

    my $headers = PAGI::Headers->new([
        ['Accept-Language' => 'fr, en;q=0.5, fr-FR;q=0'],
    ]);
    my $language = $headers->preferred_language('en', 'fr-FR', 'fr-CA');
    # fr-CA

Offer the language tags you can serve. With no Accept-Language field,
the first offer wins. An empty field alone gives no match.

For each offer, first try L<RFC 4647 basic filtering|https://www.rfc-editor.org/rfc/rfc4647#section-3.3.1>.
A request for C<fr> matches C<fr-CA>. Match whole subtags without regard
to case. The longest matching language range supplies the weight, even
when it is zero.

If no named range matches, a more specific request can fall back to
the offered tag. For example, C<fr-CA> can use C<fr>, but never selects
C<fr-FR> on its own. Use the highest positive weight among those more
specific requests. C<*> covers the remaining offers.

    # The endpoint offers fr and en.
    # Accept-Language: fr-CA, en;q=0.8            -> fr
    # Accept-Language: fr-CA, fr;q=0.2, en;q=0.8  -> en
    # Accept-Language: fr-CA, fr;q=0, en;q=0.8    -> en

The highest positive weight wins. Break ties by the number of matched
subtags, then offer order. Return the original offer or C<undef>.

=head2 preferred_encoding

    my $coding = $headers->preferred_encoding('br', 'gzip', 'identity');

Offer the HTTP content codings you can serve. C<identity> means the
original bytes. With no Accept-Encoding field, any coding is acceptable.
Prefer C<identity> if offered, otherwise take the first offer. With an
empty field only C<identity> is acceptable.

An explicit weight overrides C<*>. The highest positive weight wins,
with ties in offer order. When the client leaves C<identity> out, it is
a fallback unless C<*;q=0> excludes it. Return the original offer or
C<undef> if none qualify. See
L<RFC 9110 section 12.5.3|https://www.rfc-editor.org/rfc/rfc9110.html#section-12.5.3>.

Both language and coding selection read all occurrences of their field,
ignore malformed entries and use the last valid weight for a repeated
name. Each call chooses from the offers you pass it.

=head2 content_type

    my $type = $headers->content_type;  # e.g. text/html

Returns the lowercase media type. Both Content-Type readers return C<undef>
if the field is absent, repeated, malformed, or repeats a parameter name.

=head2 content_type_parameters

    my $params = $headers->content_type_parameters;
    my $charset = defined $params ? $params->{charset} : undef;

Returns a fresh hashref with lowercase parameter names. Values keep their
case. Quoted values have their surrounding quotes removed and quoted-pair
escapes decoded. A valid media type without parameters returns an empty
hashref.

=head2 content_disposition_parameters

Returns the parameters of a single valid Content-Disposition field, using
the same quoting and duplicate-name rules as L</content_type_parameters>.
Multipart parts use C<name> and C<filename> from this hash. A missing or
malformed field returns C<undef>.

=head1 SEE ALSO

L<PAGI::HTTPConnection>

=cut

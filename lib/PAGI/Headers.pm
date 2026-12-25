package PAGI::Headers;

use v5.24;
use warnings;
use Carp ();
use Scalar::Util ();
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

# File and ConditionalGet have already selected a GET or HEAD response.
# If-None-Match decides alone, even when it doesn't parse (RFC 9110 13.1).
my $opaque = qr/"[\x21\x23-\x7e\x80-\xff]*"/;
sub _not_modified {
    my ($self, $etag, $last_modified) = @_;
    my $fields = $self->get_all('if-none-match');
    if (@$fields) {
        my $list = join ',', @$fields;
        return 1 if $list =~ /\A[ \t]*\*[ \t]*\z/;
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
    my $modified = _http_date($last_modified) // return 0;
    return $modified <= $since;
}

my $token = qr/[!#\$%&'*+.^_`|~0-9A-Za-z-]+/;
# Quoted text excludes the quote and backslash. Either can appear escaped.
my $quoted_text = qr/[\t\x20-\x21\x23-\x5b\x5d-\x7e\x80-\xff]/;
my $quoted_pair = qr/\\[\t\x20-\x7e\x80-\xff]/;
my $quoted_content = qr/(?:$quoted_text++|$quoted_pair)*+/;

my $media_type = qr{$token/$token};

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
            next unless $q =~ /\A(?:0(?:\.[0-9]{0,3})?|1(?:\.0{0,3})?)\z/;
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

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

my $token = qr/[!#\$%&'*+.^_`|~0-9A-Za-z-]+/;
# Quoted text excludes the quote and backslash. Either can appear escaped.
my $quoted_text = qr/[\t\x20-\x21\x23-\x5b\x5d-\x7e\x80-\xff]/;
my $quoted_pair = qr/\\[\t\x20-\x7e\x80-\xff]/;

my $media_type = qr{$token/$token};

sub _parse_field {
    my ($self, $name, $leading) = @_;
    my $field = $self->get_single($name) // return;
    return unless $field =~ m{\A[ \t]*($leading)[ \t]*}gc;
    my $type = $1 =~ tr/A-Z/a-z/r;
    my %params;
    while ($field =~ /\G;[ \t]*/gc) {
        next if $field =~ /\G(?=;|\z)/;
        return unless $field =~ /\G($token)[ \t]*=[ \t]*/gc;
        my $name = $1 =~ tr/A-Z/a-z/r;
        return if exists $params{$name};
        if ($field =~ /\G($token)[ \t]*/gc) {
            $params{$name} = $1;
        } elsif ($field =~ /\G"((?:$quoted_text++|$quoted_pair)*)"[ \t]*/gc) {
            ($params{$name} = $1) =~ s/\\(.)/$1/gs;
        } else {
            return;
        }
    }
    return unless pos($field) == length($field);
    return ($type, \%params);
}

sub content_type {
    my ($type) = $_[0]->_parse_field('content-type', $media_type);
    return $type;
}

sub content_type_parameters {
    my (undef, $parameters) = $_[0]->_parse_field('content-type', $media_type);
    return $parameters;
}

sub content_disposition_parameters {
    my (undef, $parameters) = $_[0]->_parse_field('content-disposition', $token);
    return $parameters;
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

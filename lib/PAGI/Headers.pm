package PAGI::Headers;

use v5.24;
use warnings;

sub new {
    my ($class, $pairs) = @_;
    my @pairs = map { [($_->[0] =~ tr/A-Z/a-z/r), $_->[1]] } @{ $pairs // [] };
    return bless { pairs => \@pairs }, $class;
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

=head1 METHODS

=head2 new

Takes an arrayref of C<[name, value]> pairs and makes a read-only snapshot.
Names match case-insensitively in ASCII. Values are bytes and keep their
original order within each field name. Changes to the source pairs after
construction leave the snapshot intact.

=head2 get_all

Returns a fresh arrayref with every value for the given name, or an empty
arrayref for an absent field. Each occurrence contributes one value,
including any commas in that value.

=head2 get_single

Returns the value when the field occurs exactly once and C<undef> when
it is absent or repeated. A single empty field returns the empty string.
Use C<defined> when the distinction matters.

=head1 SEE ALSO

L<PAGI::HTTPConnection>

=cut

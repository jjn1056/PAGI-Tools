package PAGI::Middleware::Session::State::Header;

use v5.24;
use warnings;
use Carp ();
use PAGI::Headers ();

sub header_name {
    my ($self, $name) = @_;
    return $self->{header_name} if @_ == 1;
    Carp::croak('header_name must be an HTTP field name')
        unless defined $name && !ref $name && $name =~ /\A[!#\$%&'*+.^_`|~0-9A-Za-z-]+\z/;
    $name =~ tr/A-Z/a-z/;
    return $self->{header_name} = $name;
}

use Class::Tiny qw(header_name);

sub BUILD {
    my ($self, $args) = @_;
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("State::Header has unknown option '$name'") unless $known{$name};
    }
    $self->header_name($args->{header_name});
}

sub vary { $_[0]->header_name }

sub extract {
    my ($self, $scope) = @_;
    return PAGI::Headers->_get_single_from($scope->{headers}, $self->header_name);
}

sub inject {
    my ($self, $headers, $value) = @_;
    Carp::croak('Expected a session header value without control characters')
        unless defined $value && !ref $value && $value !~ /[^\x20-\x7e\x80-\xff]/;
    my $name = $self->header_name;
    @$headers = grep { lc($_->[0]) ne $name } @$headers;
    push @$headers, [$name, $value];
}

sub clear { $_[0]->inject($_[1], '') }

1;

__END__

=head1 NAME

PAGI::Middleware::Session::State::Header - Exchange session values in a dedicated HTTP header

=head1 SYNOPSIS

    use PAGI::Middleware::Session::State::Header;

    my $state = PAGI::Middleware::Session::State::Header->new(
        header_name => 'X-Session-ID',
    );

=head1 DESCRIPTION

Use a dedicated field for C<header_name>. It is stored in lowercase.
C<extract> reads a single value. Repeated fields count as absent.
C<inject> replaces that field on the response. C<clear> sends an empty
value. C<vary> names the request field used for cache selection.

The client remembers the last value, sends it on subsequent requests
and discards it on an empty response field. An absent response field
leaves it unchanged. Treat the value as private and use HTTPS. Keep
Authorization separate for authentication credentials.

=cut

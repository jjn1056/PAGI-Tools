package PAGI::Response::Head;

use v5.24;
use warnings;

# One request's status and headers: a copy of the response's, which the
# body is handed and may change before the start goes out. The response
# itself stays as it was built.
sub new {
    my ($class, %args) = @_;
    return bless { status => $args{status}, headers => [map { [@$_] } @{ $args{headers} }] }, $class;
}

# The status; given one, sets it.
sub status {
    my $self = shift;
    $self->{status} = shift if @_;
    return $self->{status};
}

# The values of a header, in order. Names are lowercase, here and below.
sub get {
    my ($self, $name) = @_;
    return map { $_->[1] } grep { $_->[0] eq $name } @{ $self->{headers} };
}

# One more header, after those there.
sub add {
    my ($self, $name, $value) = @_;
    push @{ $self->{headers} }, [$name, $value];
    return $self;
}

# No header of this name.
sub remove {
    my ($self, $name) = @_;
    $self->{headers} = [grep { $_->[0] ne $name } @{ $self->{headers} }];
    return $self;
}

# This header, once: every one of its name goes, and it is added.
sub set {
    my ($self, $name, $value) = @_;
    return $self->remove($name)->add($name, $value);
}

# Trailers will follow the body.
sub declare_trailers {
    my ($self) = @_;
    $self->{trailers} = 1;
    return $self;
}

# Whether trailers were declared for this request.
sub trailers { return $_[0]{trailers} ? 1 : 0 }

# The http.response.start event.
sub event {
    my ($self) = @_;
    return {
        type    => 'http.response.start',
        status  => $self->{status},
        headers => $self->{headers},
        ($self->{trailers} ? (trailers => 1) : ()),
    };
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Head - one request's status and headers, for a response's body to adjust

=head1 DESCRIPTION

Built by L<PAGI::Response>'s C<call>, once per request, from the response's
status and headers, and handed to the response's C<start> hook (see
L<PAGI::Response/start>). Changing it changes this request only.

=head1 METHODS

=head2 status

    my $status = $head->status;
    $head->status(206);

=head2 get, add, set, remove

    my @values = $head->get('vary');
    $head->add('content-range', 'bytes 0-99/1000');
    $head->set('content-length', 100);
    $head->remove('content-length');

Names are lowercase. C<get> returns every value of a name, in order.
C<add> puts one more header after those there; C<set> replaces every
header of the name with one; C<remove> takes every one away. Each but
C<get> returns the head.

=head2 declare_trailers

    $head->declare_trailers;

The start will say trailers follow the body.

=head2 trailers

True if C<declare_trailers> was called for this request.

=head2 event

The C<http.response.start> event for this head.

=cut

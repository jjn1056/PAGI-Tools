package PAGI::Response::Stream::Producer;

use v5.24;
use warnings;
use Carp ();
use Future;
use Future::AsyncAwait;
use Scalar::Util ();

sub from_code {
    my ($class, $code) = @_;
    return bless { code => $code }, $class;
}

sub produce {
    my ($self, $writer) = @_;
    return $self->{code}->($writer);
}

sub from_items {
    my ($class, $items) = @_;
    if (ref $items eq 'ARRAY') {
        return $class->from_code(async sub {
            my ($writer) = @_;
            for my $item (@$items) {
                await $writer->write_item($item);
            }
            return;
        });
    }

    unless (Scalar::Util::blessed($items) && $items->can('next_item')) {
        local our @CARP_NOT = (scalar caller);
        Carp::croak('items must be an array reference, or a source: an object with a next_item method');
    }
    my $code = async sub {
        my ($writer) = @_;
        while (defined(my $item = await Future->wrap($items->next_item))) {
            await $writer->write_item($item);
        }
        return;
    };
    my $producer = $class->from_code($code);
    $producer->{cursor} = $items if $items->can('close');
    return $producer;
}

sub close {
    my ($self, $outcome) = @_;
    return unless exists $self->{cursor};
    return $self->{cursor}->close($outcome);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Stream::Producer - build a stream producer from a callback or items

=head1 DESCRIPTION

C<from_code($callback)> wraps a callback that takes a writer and returns a
Future. C<from_items($items)> wraps an array or a cursor with C<next_item>.
Its C<produce($writer)> awaits each C<write_item> before reading again.
C<close($outcome)> delegates to the cursor when it supports cleanup.

=cut

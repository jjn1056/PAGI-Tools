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
            my $index = 0;
            while ($writer->is_connected && $index < @$items) {
                await $writer->write_item($items->[$index++]);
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
        while ($writer->is_connected) {
            my $item = await $writer->connection->cancel_on_end(sub {
                $items->next_item
            });
            last unless $writer->is_connected && defined $item;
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
    return Future->done unless exists $self->{cursor};
    return $self->{cursor}->close($outcome);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Stream::Producer - build a stream producer from a callback or items

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Response::Stream;
    use PAGI::Response::Stream::Producer;

    # The cursor's next_item supplies one line of UTF-8 bytes at a time.
    sub log_response ($cursor) {
        return PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            body => PAGI::Response::Stream::Producer->from_items($cursor),
        );
    }

=head1 DESCRIPTION

Stream uses this class internally to turn a C<body> callback into a
producer. L<PAGI::Response::NDJSON> uses it to turn its C<items> argument
into one. The same constructors are available to application and framework
authors. You can pass the resulting object as C<body>, as above, or return
it from a response subclass's L<PAGI::Response::Stream/prepare_body>.

The producer interface is duck typed. When writing a producer of your
own, implement C<produce($writer)> in an ordinary Perl class and add
C<close($outcome)> if it owns a resource or records the result of the final
send. Both methods return Futures. No inheritance is required.
See L<PAGI::Response::Stream/PRODUCER INTERFACE> for the full contract,
including when the writer calls each method and how cancellation works.

=head1 CONSTRUCTORS

=head2 from_code

Wrap a callback that takes a writer and returns a Future. Calling
C<produce($writer)> returns the callback's own Future.
L<PAGI::Response::Stream> uses this constructor when you pass a subref as C<body>.

=head2 from_items

    my $body = PAGI::Response::Stream::Producer->from_items($items);

Pass an array reference or a cursor with a C<next_item> method. The producer
reads one item at a time and awaits L<PAGI::Response::Writer/write_item>
before reading another. The response supplies the format through C<format_item>.

Each request starts an array at the beginning, including a tied array.
An C<undef> element is passed to the writer like any other value.
A cursor returns a Future from C<next_item>. The result
C<undef> marks the end. If it has a C<close> method, the producer forwards
the outcome even when the client disconnects before the first read.

If a conditional response bypasses the writer, the caller retains cleanup
of an already-open cursor. See L<PAGI::Response::Stream/When cleanup starts>.

A producer holding an open cursor belongs to one request. To reuse a
response with a byte source, open a fresh source inside the producer
and pass it to L<PAGI::Response::Writer/pipe_from>. The producer owns
the borrowed source and must release it. A pending cursor read can be
cancelled on disconnect. Give each request its own operation.

=head1 WRITING YOUR OWN PRODUCER

Suppose an orders cursor already has an asynchronous C<next_order> method
that yields a hashref for each order and C<undef> at the end. A producer
can read the cursor directly and let the NDJSON response encode each order.

    use v5.40;
    use PAGI::Response::NDJSON;

    package OrderExport {
        use Future::AsyncAwait;

        sub new ($class, $cursor) {
            return bless { cursor => $cursor }, $class;
        }

        async sub produce ($self, $writer) {
            while ($writer->is_connected) {
                my $order = await $writer->connection->cancel_on_end(sub { $self->{cursor}->next_order });
                last unless $writer->is_connected && defined $order;
                await $writer->write_item($order);
            }
        }

        async sub close ($self, $outcome) {
            $self->{cursor}->finish;
        }
    }

    sub orders_response ($cursor) {
        return PAGI::Response::NDJSON->new(body => OrderExport->new($cursor));
    }

C<produce> returns a Future that completes after the last write.
C<close> releases this request's cursor even if the client disconnects
before the first read. This cursor finishes synchronously. For an asynchronous cursor, use
C<< await $self->{cursor}->finish >> in C<close>. Explicit cancellation of the response
Future can interrupt cleanup. See L<PAGI::Response::Stream/TIMING OUT A STREAM>.

=cut

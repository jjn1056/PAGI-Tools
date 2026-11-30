package PAGI::Response::Stream::Items;

use v5.24;
use warnings;
use Carp ();
use Future;
use Future::AsyncAwait;
use Scalar::Util ();

# A source of items, made into a source of chunks: what a stream's body is.
# For a format whose content comes an item at a time.
sub new {
    my ($class, %args) = @_;
    Carp::croak('source must be a source of items: an object with a next_item method')
        unless Scalar::Util::blessed($args{source}) && $args{source}->can('next_item');
    Carp::croak('format must be code that makes an item into bytes, format => sub { my ($item) = @_; ... }')
        unless ref $args{format} eq 'CODE';
    return bless { source => $args{source}, format => $args{format} }, $class;
}

# The next chunk: the next item, formatted. The item may come as a Future;
# undef, or a Future of it, is the end, and isn't formatted.
async sub next_chunk {
    my ($self) = @_;
    my $item = await Future->wrap($self->{source}->next_item);
    return undef unless defined $item;
    return $self->{format}->($item);
}

# The stream has ended: the item source is told, if it wants to know.
sub close {
    my ($self, $outcome) = @_;
    return unless $self->{source}->can('close');
    return $self->{source}->close($outcome);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Stream::Items - a source of items, as the source of chunks a stream takes

=head1 SYNOPSIS

    use PAGI::Response::Stream;
    use PAGI::Response::Stream::Items;

    my $response = PAGI::Response::Stream->new(
        content_type => 'text/csv; charset=utf-8',
        body         => PAGI::Response::Stream::Items->new(
            source => $orders,                                              # has next_item
            format => sub ($row) { Encode::encode('UTF-8', join(',', @$row) . "\r\n") },
        ),
    );

=head1 DESCRIPTION

A L<PAGI::Response::Stream> knows one kind of source: an object with
C<next_chunk>, giving bytes (L<PAGI::Response::Stream/PULL OR PUSH>). Data
often comes an item at a time instead, a row from a cursor, a record from a
queue. This makes one into the other: it asks an item source for each next
item, and gives the item formatted as bytes.

It is how a format with an argument of its own for items takes a source of
them: the format converts the argument into a C<body> with this when the
response is built, and everything after is Stream's.
L<PAGI::Response::NDJSON> does it for C<items>;
L<PAGI::Response::Stream/SUBCLASSING> shows a format of your own doing it.

=head1 CONSTRUCTOR ARGUMENTS

=over 4

=item source

Required: the item source, an object with a C<next_item> method. It
returns the next item, or a Future of it; C<undef>, or a Future of it, is
the end, as a cursor says it has no more. So a source can't give an item
that is C<undef>.

If it has a C<close> method, that is called once when the stream ends,
however it ends, with the outcome: C<< $source->close($outcome) >>, as a
chunk source's is (L<PAGI::Response::Stream/PULL OR PUSH>).

=item format

Required: code that makes one item into bytes, C<< sub ($item) { ... } >>.
It is called for each item, never for the end. If it dies, the stream
fails there, as it does when a chunk source dies.

If the adapter is kept as a response's C<body>, keep the formatter free of
that response: the response holds its body, so code that closed over the
response would make a cycle. A formatter that needs the response belongs
to an adapter made for one request
(L<PAGI::Response::Stream/stream_body>).

=back

Anything else for either dies at C<new>.

=head1 METHODS

=head2 next_chunk

    my $bytes = await $items->next_chunk;

The next item, formatted; C<undef> at the end. It returns a Future.

=head2 close

    $items->close($outcome);

Passes the outcome on to the item source's C<close>, if it has one, and
returns what that returns.

=head1 SEE ALSO

L<PAGI::Response::Stream>, L<PAGI::Response::NDJSON>, L<PAGI::Response::Writer/pipe_from>

=cut

package PAGI::Response::NDJSON;

use v5.24;
use warnings;
use parent 'PAGI::Response::Stream';
use Carp ();
use PAGI::Response::Stream::Producer;
use PAGI::Response::JSON;

sub prepare_body {
    my ($self, $args) = @_;
    Carp::croak('items and body are mutually exclusive') if exists $args->{items} && exists $args->{body};
    return $self->SUPER::prepare_body($args) unless exists $args->{items};

    return PAGI::Response::Stream::Producer->from_items($args->{items});
}

sub default_content_type { return 'application/x-ndjson' }

# JSON's settings, so the two formats encode alike.
sub json_encoder { return PAGI::Response::JSON->json_encoder }

# One item: its JSON, then a newline.
sub format_item {
    my ($self, $item) = @_;
    return $self->encode_json($item) . "\n";
}

# An item as JSON, with json_encoder, as PAGI::Response::JSON's does. A
# failure is the encoder's own error; a subclass overrides this to say more.
sub encode_json {
    my ($self, $data) = @_;
    return $self->json_encoder->encode($data);
}

1;

=encoding UTF-8

=head1 NAME

PAGI::Response::NDJSON - a stream of JSON values, one a line

=head1 SYNOPSIS

Pass an array reference to stream its records one JSON line at a time.

    use PAGI::Response::NDJSON;

    my $response = PAGI::Response::NDJSON->new(items => [{ id => 1 }, { id => 2 }]);

When you fetch records as you go, pass an object with a C<next_item> method.
The C<People> example under L</items> wraps a database cursor.

    my $response = PAGI::Response::NDJSON->new(items => People->new(cursor => $cursor));

=head1 DESCRIPTION

A L<PAGI::Response::Stream> for newline-delimited JSON: each item is sent
as JSON, encoded as UTF-8, then a newline. JSON escapes a newline inside a
string, so each item is one line. The type is C<application/x-ndjson>
unless you give one.

Items are plain data, as L<PAGI::Response::JSON>'s content is, and any JSON
value: a hash, an array, a string, a number. An object, whatever methods it
has, or a code reference, dies with the encoder's own error. Turn an object
into data before you give it, give the response an encoder that converts
objects (L</json_encoder>), or say something of your own when one fails
(L</encode_json>).

NDJSON is also Stream's example of a format: a default type and a
C<format_item>. See L<PAGI::Response::Stream/SUBCLASSING> to make one of your
own.

=head1 CONSTRUCTOR ARGUMENTS

As L<PAGI::Response::Stream>'s, with these differences. Give C<items> or
C<body>, exactly one: both, or neither, dies at C<new>.

=over 4

=item items

The items, in one of two forms.

An array reference. Each request reads the array from the beginning,
encoding one item at a time and waiting for the write before fetching the
next element. A tied array can fetch a database row on each access, so
construction never walks the array to measure it. An C<undef> element
produces a C<null> line. An encoding error can occur after earlier
lines have been sent.

Or a source: an object with a C<next_item> method. The writer awaits each
write before asking for the next item. C<next_item> returns a Future for an
item. A cursor signals EOF with C<undef>. Use an array or C<write_item>
to send a JSON C<null> line.

    package People {
        use v5.40;
        use Future::AsyncAwait;
        sub new ($class, %args) { bless {%args}, $class }
        async sub next_item ($self) { return await $self->{cursor}->next_row }   # a hash, or undef at the end
        async sub close ($self, $outcome) { $self->{cursor}->finish }   # told how it ended; may ignore it
    }

Nothing is sent until the first item is in hand, so a source that dies
before it leaves the error to be answered with another response
(L<PAGI::Middleware::ErrorHandler>). After that the status has gone: a
failure, an item JSON can't carry included, ends the response incomplete,
and C<call> fails with it.

A disconnect stops further pulls. The current C<next_item> can finish,
including any required database work. Late failures propagate. For a
cursor that can wait indefinitely, provide a deadline or arrange a
wakeup as in L<PAGI::Response::Stream/A BODY THAT RUNS UNTIL THE CLIENT LEAVES>.
A pending read or write settles before
cleanup. For arrays, elements are fetched lazily and an undefined element
encodes as JSON null. For cursors C<undef> means EOF. The producer forwards
the final outcome to the source's optional C<close>. For the case where
a conditional response skips the writer, see
L<PAGI::Response::Stream/When cleanup starts>.

Anything else given as C<items> dies at C<new>.

In both forms, C<< $response->body >> is the prepared body object.
Reading and encoding begin when the response is served. Neither form
gets an automatic Content-Length. If you know the exact encoded byte
length, including the newlines, supply it in C<headers>. See
L<PAGI::Response::Stream/Supply a known Content-Length>.

=item body

For a producer that pushes values, use the C<body> callback inherited from
L<PAGI::Response::Stream/PULL OR PUSH>. Call C<< await $writer->write_item($value) >>
to send one NDJSON line. Passing C<undef> writes a C<null> line.
It also accepts a prepared producer with C<produce($writer)>. To relay
preformatted NDJSON bytes, use L<PAGI::Response::Writer/pipe_from>:

    package Lines {
        use v5.40;
        use Future;
        sub new ($class, $upstream) { bless { upstream => $upstream }, $class }
        sub produce ($self, $writer) {
            $self->{source} = $self->{upstream}->open_byte_source;
            return $writer->pipe_from($self->{source});
        }
        sub close ($self, $outcome) {
            return Future->done unless my $source = delete $self->{source};
            return $source->close($outcome);
        }
    }

    PAGI::Response::NDJSON->new(body => Lines->new($upstream));

The pipe forwards the bytes unchanged. Each request's producer releases
the opened byte source, even on a read or send failure.

=back

Compare C</array> in F<examples/response/ndjson.pl> with C</bytes>
in F<examples/response/ndjson-source.pl>. The former encodes two records.
The latter opens saved lines in C<produce> and releases the handle in
C<close>. Both send the same bytes. Passing a saved line to C<write_item>
would encode the whole line as a JSON string.

=head1 METHODS

=head2 prepare_body

L<PAGI::Response::Stream::Producer/from_items> prepares the producer for an array
or an item cursor.
An explicit C<body> is prepared by L<PAGI::Response::Stream/prepare_body>.

=head2 format_item

    my $line = $response->format_item($value);

C<$value> as JSON from L</encode_json>, then a newline.

=head2 encode_json

    my $json = $response->encode_json($item);

C<$item> as JSON, with L</json_encoder>, as L<PAGI::Response::JSON/encode_json>
does: a failure is the encoder's own error. Override it, as shown there, to
say more, or handle a failure some other way.

=head2 json_encoder

    my $encoder = $response->json_encoder;

The JSON encoder, the same one L<PAGI::Response::JSON> uses: UTF-8 output,
any JSON value (not only objects and arrays), and no object conversion.
Object keys come out in no particular order. To change the settings, sorted
keys or a JSON module of your choosing say, override it, as described under
L<PAGI::Response::JSON/json_encoder>:

    package Sorted::NDJSON {
        use v5.40;
        use parent 'PAGI::Response::NDJSON';
        use JSON::MaybeXS ();
        sub json_encoder ($self) { JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1, canonical => 1) }
    }

=head2 default_content_type

    my $type = $response->default_content_type;   # 'application/x-ndjson'

=head1 SEE ALSO

L<PAGI::Response::Stream>, L<PAGI::Response::JSON>

=cut

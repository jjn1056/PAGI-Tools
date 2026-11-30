package PAGI::Response::NDJSON;

use v5.24;
use warnings;
use parent 'PAGI::Response::Stream';
use Carp ();
use Scalar::Util ();
use PAGI::Response::JSON;
use PAGI::Response::Stream::Items;

# Whether the body came as items is kept for when a request streams it.
sub prepare {
    my ($self, $args) = @_;
    $self->{from_items} = exists $args->{items} ? 1 : 0;
    return $self->SUPER::prepare($args);
}

# The body, from items or from body, one of them; items are made into what
# Stream takes. In an array they are all known now: their lines are made
# here, so one JSON can't carry dies when you build the response, and they
# are sent whole, with their length. A source of items, an object with
# next_item, is kept as it is, and made into a source of chunks for each
# request (stream_body). body is Stream's, as it is.
sub prepare_body {
    my ($self, $args) = @_;
    Carp::croak('give items or body, not both: items for the values, body for code that writes them')
        if exists $args->{items} && exists $args->{body};
    Carp::croak('items or body is required: items => \@items, or a source (an object with a next_item method), '
        . 'or body => async sub { my ($writer) = @_; ... }')
        unless exists $args->{items} || exists $args->{body};
    my $items = $args->{items};
    return join '', map { $self->format_item($_) } @$items if ref $items eq 'ARRAY';
    return $self->SUPER::prepare_body($args) unless exists $args->{items};
    Carp::croak('items must be an array reference, or a source: an object with a next_item method')
        unless Scalar::Util::blessed($items) && $items->can('next_item');
    return $items;
}

# What a request streams. A source of items is made into a source of
# chunks here, each item its line by this response's format_item: the
# adapter holds the response, and lasts only as long as the request.
sub stream_body {
    my ($self) = @_;
    my $body = $self->SUPER::stream_body;
    return $body unless $self->{from_items} && Scalar::Util::blessed($body);
    return PAGI::Response::Stream::Items->new(source => $body, format => sub { $self->format_item($_[0]) });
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

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response::NDJSON;

    my $app = async sub ($scope, $receive, $send) {
        die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';

        # items you have: sent at once, with a Content-Length
        my $response = PAGI::Response::NDJSON->new(items => [{ id => 1 }, { id => 2 }]);

        # items as they come: a source is asked for each next one
        $response = PAGI::Response::NDJSON->new(items => People->new(cursor => $cursor));

        # or code that writes them
        $response = PAGI::Response::NDJSON->new(body => async sub ($writer) {
            while (defined(my $person = await $cursor->next)) {
                await $writer->write_item($person);    # one line of JSON
            }
        });

        await $response->call($scope, $receive, $send);
    };

    $app;

=head1 DESCRIPTION

A L<PAGI::Response::Stream> for newline-delimited JSON: each item is sent
as JSON, encoded as UTF-8, then a newline. JSON escapes a newline inside a
string, so each item is one line. The type is C<application/x-ndjson>
unless you give one.

The items come as C<items>, an array of them or a source that is asked for
each; or as Stream's C<body>, code that writes each with
C<< $writer->write_item($value) >>, or a source of bytes that are NDJSON
already (L</CONSTRUCTOR ARGUMENTS>). Everything
else, the writer, the end, cancellation when the client leaves and
C<on_close>, is Stream's.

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

An array reference, when they are all known now. The lines are made when
you build the response, so an item JSON can't carry dies there, before
anything is sent. They go as one body event, with a Content-Length, as a
L<PAGI::Response::JSON>'s body does; nothing is streamed. An C<undef> in
the array is a C<null> line.

Or a source: an object with a C<next_item> method. It is asked for each
next item, and the item is written as a line, the write waited for before
it is asked again, so there is no length. C<next_item> may return the item or a
Future of it (an C<async sub> does). C<undef>, or a Future of it, is the
end, as a cursor says it has no more; so a source can't send a C<null>
line, and an array can.

    package People {
        use v5.40;
        use Future::AsyncAwait;
        sub new ($class, %args) { bless {%args}, $class }
        async sub next_item ($self) { return await $self->{cursor}->next_row }   # a hash, or undef at the end
        sub close ($self, $outcome) { $self->{cursor}->finish }   # told how it ended; may ignore it
    }

Nothing is sent until the first item is in hand, so a source that dies
before it leaves the error to be answered with another response
(L<PAGI::Middleware::ErrorHandler>). After that the status has gone: a
failure, an item JSON can't carry included, ends the response incomplete,
and C<call> fails with it.

The source is run as any stream body is: a client that leaves cancels it,
it isn't asked again, and a Future it returned is cancelled where it was
being waited for, so return a Future of your own for each item, not one
shared with another request. If it has a C<close> method, that is called
exactly once when the stream ends, however it ends, and given the outcome
(L<PAGI::Response::Stream/PULL OR PUSH>).

Anything else given as C<items> dies at C<new>.

C<< $response->body >> is the array's lines, as bytes, or the source of
items as you gave it.

=item body

L<PAGI::Response::Stream>'s C<body>, exactly: what Stream takes, NDJSON
takes.

Code, an async sub given the writer, for control over the writing: it
writes each item with C<write_item>, and can mix in C<on_close>, trailers,
or a decision between items. C<undef> written this way is a C<null> line.

Or a source of chunks, an object with C<next_chunk>: bytes that are NDJSON
already, sent as they are and not encoded again. That is how an upstream
NDJSON stream is relayed. A source of items goes in C<items>.

C<< $response->body >> is the code or the source, as you gave it.

=back

=head1 METHODS

=head2 prepare_body

The body: the lines of an C<items> array, in hand; or the source of items,
as given; or Stream's C<body>; it dies unless exactly one of C<items> and C<body> is
given.

=head2 stream_body

L<PAGI::Response::Stream/stream_body>: a source of items is made into a
source of chunks for the request, with L<PAGI::Response::Stream::Items>,
each item formatted by this response's C<format_item>. Anything else is
streamed as it is.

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

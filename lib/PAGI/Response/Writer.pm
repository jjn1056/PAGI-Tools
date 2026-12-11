package PAGI::Response::Writer;

use v5.24;
use warnings;
use Encode ();
use Future;
use Future::AsyncAwait;
use Scalar::Util ();

# Built by PAGI::Response::Stream for one request, and given to its body.
sub new {
    my ($class, %args) = @_;
    return bless { %args, closeables => [] }, $class;
}

# Run one request's producer and wait for its sends and cleanup.
async sub run_body {
    my ($self, $body) = @_;
    # Body cleanup runs first, even when the client left before the first read.
    $self->_closes($body);
    my $connection = $self->connection;
    if (defined $connection->disconnect_reason) {
        await $self->_ended('disconnected');
        return;
    }

    my $ok = eval {
        # Pass the producer's own Future so run_until_end observes its cancellation.
        await $connection->run_until_end(sub {
            return Future->call(sub { $body->produce($self) });
        });
        await $self->_finish_response if $connection->is_connected;
        1;
    };
    my $error = $@;
    # A disconnect can arrive during the final send, after the body returned.
    my $outcome = !$ok ? 'failed' : defined $connection->disconnect_reason ? 'disconnected' : 'finished';
    await $self->_ended($outcome);
    die $error unless $ok;
    return;
}

# One body chunk. An empty one sends nothing, so not the start either: the
# response sends that before the first event.
async sub write {
    my ($self, $bytes) = @_;
    return unless defined $bytes && length $bytes;
    await $self->{send}->({ type => 'http.response.body', body => $bytes, more => 1 });
    return;
}

# Characters, written as UTF-8. Text UTF-8 can't carry croaks here, at the
# call; your string is left as it was.
sub write_text {
    my ($self, $text) = @_;
    return $self->write(Encode::encode('UTF-8', $text, Encode::FB_CROAK));
}

# An item, written as the response's format_item makes it.
sub write_item {
    my ($self, $item) = @_;
    return $self->write($self->{response}->format_item($item));
}

# Every chunk of a source, written in turn: its next_chunk returns bytes or
# a Future of them, and undef when there are no more.
async sub pipe_from {
    my ($self, $source) = @_;
    $self->_closes($source);
    await $self->write_chunks($source);
    return;
}

# A prepared stream has already registered its source cleanup.
async sub write_chunks {
    my ($self, $source) = @_;
    while (defined(my $chunk = await Future->wrap($source->next_chunk))) {
        await $self->write($chunk);
    }
    return;
}

# A source with a close has it called once the stream has ended, and told
# how: finished, disconnected or failed. WSGI, Rack and PSGI call an
# optional close on a body too, with nothing; the outcome lets a source
# roll back what a failure left half done.
sub _closes {
    my ($self, $source) = @_;
    return unless $source->can('close');
    # Piping from the same source twice still closes it once for this request.
    my $id = Scalar::Util::refaddr($source);
    return if $self->{closing}{$id};
    $self->{closing}{$id} = 1;
    push @{ $self->{closeables} }, $source;
    return;
}

sub head { return $_[0]{head} }

# The request's pagi.connection.
sub connection { return $_[0]{connection} }

# How the stream ended: finished, disconnected or failed; undef while it runs.
sub outcome { return $_[0]{outcome} }

sub set_trailers {
    my ($self, $trailers) = @_;
    $self->{trailers} = $trailers;
    return;
}

# The last body event, then any trailers declared for this request.
async sub _finish_response {
    my ($self) = @_;
    await $self->{send}->({ type => 'http.response.body', body => '', more => 0 });
    return unless $self->{head}->trailers;
    await $self->{send}->({ type => 'http.response.trailers', headers => $self->{trailers} // [] });
    return;
}

# The body was registered first. Await each close outside run_until_end.
async sub _ended {
    my ($self, $outcome) = @_;
    $self->{outcome} = $outcome;
    for my $source (@{ delete $self->{closeables} }) {
        my $ok = eval { await Future->wrap($source->close($outcome)); 1 };
        warn ref($source) . " close failed: $@" unless $ok;
    }
    return;
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Writer - what a stream's body writes with

=head1 SYNOPSIS

    PAGI::Response::Stream->new(body => async sub ($writer) {
        await $writer->write("bytes\n");
        await $writer->write_text("characters, as UTF-8 🌍\n");
        await $writer->pipe_from($source);
    });

=head1 DESCRIPTION

L<PAGI::Response::Stream> makes one for each request and gives it to the
body. To give the body a writer of your own, subclass this and name it
with L<PAGI::Response::Stream/writer_class>.

Each write returns a Future, done once the server has taken the chunk:
await it, and you write no faster than the server takes. Writes made
without waiting go out in the order you made them, as long as you keep
their Futures and await them together:

    await Future->needs_all(map { $writer->write($_) } @chunks);

A write whose Future nobody keeps is lost: Perl drops it unsent, with a
"lost its returning future" warning.

=head1 RUNNING A BODY

=head2 new

    my $writer = $class->new(
        response   => $response,
        head       => $head,
        send       => $send,
        connection => $scope->{'pagi.connection'},
    );

Construct a writer for one request. C<response> supplies the item formatter.
C<head> is the request's L<PAGI::Response::Head>. C<send> accepts a body or
trailers event and returns a Future. Stream supplies the sender that emits
the response start before the first such event.

=head2 run_body

    await $writer->run_body($body);

Call once on a fresh writer with a prepared body object. The writer runs
C<< $body->produce($writer) >> under the connection's C<run_until_end>. When it
returns successfully and the connection is still open, the writer sends
the final body event and any declared trailers. If the client has already
left, the producer is skipped. If it leaves while the producer is running,
the connection cancels the producer.

The writer records its L</outcome> and calls the body's optional C<close($outcome)>,
even when production was skipped. It then closes sources given to L</pipe_from>
in registration order. The writer awaits each close before starting the next.
A cleanup failure produces a warning. Any producer or send error propagates
after the remaining sources close. For cancellation of the request Future, see
L<PAGI::Response::Stream/TIMING OUT A STREAM>.

=head1 METHODS

=head2 write

    await $writer->write($bytes);

One chunk of the body. The response sends the start before the first. An empty or
undefined chunk sends nothing, not even the start. Once the client has gone,
the server sends nothing, and the stream cancels the body at the write
(L<PAGI::Response::Stream/DESCRIPTION>).

It sends what it's given as bytes, so encode text first, or use
C<write_text>. A character above 255 is refused at the send, but one below,
the C<ü> in C<"Grüße"> say, goes out as a single byte, which a UTF-8 client
reads wrong. See L<PAGI::Response::Stream/UTF-8>.

=head2 write_text

    await $writer->write_text($characters);

Characters, written as UTF-8. A character UTF-8 can't carry, a lone
surrogate such as C<"\x{D800}">, dies here, at the call, with L<Encode>'s
error. Your string is left as it was.

=head2 write_item

    await $writer->write_item($item);

The item, written as the response's
L<PAGI::Response::Stream/format_item> makes it. On a plain Stream that's the
item as it is.

=head2 write_chunks

    await $writer->write_chunks($source);

Read from C<next_chunk> until it gives C<undef>, awaiting each chunk and
its L</write> before reading again. Use this inside a producer that
already owns the source and handles its cleanup. Use L</pipe_from> when
the writer should register the source's cleanup.

=head2 pipe_from

    await $writer->pipe_from($source);

Use C<pipe_from> when the writer should close the source at stream end.
If your producer already closes the source, drain it with L</write_chunks>.

Writes each chunk a source gives, until it gives C<undef>. The source is any
object with C<next_chunk>, returning bytes or a Future of them; each chunk
is written, and waited for, before the next is asked for. Empty chunks are
skipped. The source should be the request's own: a client leaving cancels
the Future C<next_chunk> returned.

If the source has a C<close> method, it is called once when the stream
ends, however it ends, and whether or not the source had given its last
chunk. It is given the L</outcome>, C<< $source->close($outcome) >>:
C<finished>, C<disconnected> or C<failed>. A source may ignore it; one
that needs to can commit on C<finished> and roll back otherwise. The writer awaits any Future returned by C<close>. A source without one is left alone.

Piping the same object several times registers one close per request.
This also applies when a producer calls C<< $writer->pipe_from($self) >>.

WSGI (PEP 3333), Rack and PSGI give a response body the same optional
C<close>, and pass it nothing; we pass the outcome.

=head2 set_trailers

    $writer->set_trailers([['x-body-length', $bytes_written]]);

Sets this request's trailer fields from an arrayref of name/value pairs.
You can call it any time while producing the body and keep writing. Each
call replaces the previous pairs and returns immediately.

When the body returns, the stream sends the final body event, then the
trailers if the request declared them. If the body dies or the final body
send fails, the stream skips the trailers. See
L<PAGI::Response::Stream/has_trailers>.

=head2 head

    $writer->head->set('x-total-count', $count);

Returns this request's L<PAGI::Response::Head>. Finish editing it before
starting the first nonempty write. That write can send the headers while
its Future is still pending. An empty write sends nothing. For an empty
result, set the headers before returning from the producer.

=head2 connection

    my $connection = $writer->connection;

The request's C<pagi.connection> (L<PAGI::Spec::Www/Connection State>).
Use C<on_end> for synchronous observation of transport termination. Put
resource cleanup that returns a Future in the producer's or source's C<close>.

=head2 outcome

    my $how = $writer->outcome;

How the stream ended: C<finished>, C<disconnected> or C<failed>
(L<PAGI::Response::Stream/HOW A STREAM ENDS>). C<undef> while the body
runs. The writer sets it before closing the producer and piped sources.

=head1 SEE ALSO

L<PAGI::Response::Stream>

=cut

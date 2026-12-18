package PAGI::Response::Writer;

use v5.24;
use warnings;
use Encode ();
use Future::AsyncAwait;
use PAGI::Utils ();

# Built by PAGI::Response::Stream for one request, and given to its body.
sub new {
    my ($class, %args) = @_;
    return bless { %args }, $class;
}

# Run one request's producer and wait for its sends and cleanup.
async sub run_body {
    my ($self, $body) = @_;
    my $ok = eval {
        if ($self->is_connected) {
            await $body->produce($self);
            await $self->_finish_response if $self->is_connected;
        }
        1;
    };
    my $error = $@;
    my $reason = $self->connection->disconnect_reason;
    my $failed = !$ok && !PAGI::Utils::_interrupted($error, $reason);
    my $outcome = $failed ? 'failed' : defined $reason ? 'disconnected' : 'finished';
    $self->{outcome} = $outcome;
    if ($body->can('close')) {
        my $closed = eval { await $body->close($outcome); 1 };
        unless ($closed) {
            die $@ unless $failed;
            warn ref($body) . " close failed: $@";
        }
    }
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

# Each next_chunk returns a Future for bytes or undef at EOF.
async sub pipe_from {
    my ($self, $source) = @_;
    while ($self->is_connected) {
        my $chunk = await $source->next_chunk;
        last unless $self->is_connected && defined $chunk;
        await $self->write($chunk) if length $chunk;
    }
    return;
}

sub is_connected { return $_[0]->connection->is_connected }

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
    return unless $self->is_connected && $self->{head}->trailers;
    await $self->{send}->({ type => 'http.response.trailers', headers => $self->{trailers} // [] });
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

Await each write before reading more. That gives the client time to
catch up and lets a middleware send finish, even after disconnect.
The producer owns every write it starts. For a bounded batch of chunks
already in hand, join all writes before propagating an error.

    my @writes = map { $writer->write($_) } @chunks;
    await Future->wait_all(@writes);
    my $reason = $writer->connection->disconnect_reason;
    my ($interrupted, $error);
    for my $write (@writes) {
        next if $write->is_done;
        my (undef, $category, $cause) = $write->is_failed ? $write->failure : ();
        if (($category // '') eq 'pagi.disconnected' && defined $reason
                && defined $cause && $cause eq $reason) {
            $interrupted //= $write;
        } else {
            $error //= $write;
        }
    }
    $error->get if $error;
    $interrupted->get if $interrupted;

One write can fail while another is still recording an audit. Check
every result after the join so a disconnect cannot hide a failed audit.
If all failures are interruptions of this connection, propagate the
first one. Writer keeps no list of outstanding writes.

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

Call once with a prepared producer. Writer awaits C<produce($writer)>
directly. On success while connected
it sends the final body and then any declared trailers. A disconnect
before entry skips production. A producer or send failure takes precedence
over disconnect.

Writer records L</outcome> and awaits the producer's optional
C<close($outcome)> once, even when it skipped production. A cleanup
failure propagates after success or disconnect. If production failed
independently, Writer warns about cleanup and preserves the production
error. The producer releases every resource
it acquired, including when another release fails. See
L<PAGI::Response::Stream/TIMING OUT A STREAM>.

=head1 METHODS

=head2 write

    await $writer->write($bytes);

One chunk of the body. The response sends the start before the first. An empty or
undefined chunk sends nothing, not even the start. A send interrupted by a
disconnect and a new send after it both fail with C<pagi.disconnected>.
Use L</is_connected> before starting expensive work. A true result cannot
guarantee the next send will succeed.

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

=head2 is_connected

    while ($writer->is_connected) {
        my $bytes = await $source->next_chunk;
        last unless $writer->is_connected && defined $bytes;
        await $writer->write($bytes);
    }

A shortcut for C<< $writer->connection->is_connected >>. This example
assumes the source returns a Future.
Await required work directly with its own timeout.

=head2 pipe_from

    await $writer->pipe_from($source);

Borrow a byte source. C<next_chunk> returns a Future that gives bytes.
After disconnect the writer awaits a pending read, discards its bytes and
stops pulling. It never calls C<stop> on the source. The owner of a private
subscription can register a wakeup with C<on_end>. Wait for each write before
pulling again. Empty chunks are skipped and C<"0"> is sent. Read and send
errors propagate. Use an explicit loop for an item needing acknowledgement.

C<undef> means EOF. The stream remains open for more writes or trailers.
The producer owns the source and releases it on every exit. Piping twice
does not register cleanup. When the producer pipes itself, Writer calls
its C<close> once in its capacity as producer.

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
resource cleanup that returns a Future in the producer's C<close>.

=head2 outcome

    my $how = $writer->outcome;

How the stream ended: C<finished>, C<disconnected> or C<failed>
(L<PAGI::Response::Stream/HOW A STREAM ENDS>). C<undef> while the body
runs. The writer sets it before closing the producer.

=head1 SEE ALSO

L<PAGI::Response::Stream>

=cut

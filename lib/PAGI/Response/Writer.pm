package PAGI::Response::Writer;

use v5.24;
use warnings;
use Encode ();
use Future;
use Future::AsyncAwait;

# Built by PAGI::Response::Stream for one request, and given to its body.
sub _new {
    my ($class, %args) = @_;
    return bless { %args, on_close => [] }, $class;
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
sub pipe_from {
    my ($self, $source) = @_;
    return $self->_pipe($source, 'next_chunk', 'write');
}

# A source's pieces, each asked for with one method and written with
# another, until it gives undef. Its close, if it has one, is called when
# the stream ends, however it ends.
async sub _pipe {
    my ($self, $source, $next, $write) = @_;
    $self->_closes($source);
    while (defined(my $piece = await Future->wrap($source->$next))) {
        await $self->$write($piece);
    }
    return;
}

# A source with a close has it called once the stream has ended, and told
# how: finished, disconnected or failed. WSGI, Rack and PSGI call an
# optional close on a body too, with nothing; the outcome lets a source
# roll back what a failure left half done.
sub _closes {
    my ($self, $source) = @_;
    $self->on_close(sub { $source->close($_[0]->outcome) }) if $source->can('close');
    return;
}

# Cleanup, run once the stream has ended: finished, left, or failed.
sub on_close {
    my ($self, $callback) = @_;
    push @{ $self->{on_close} }, $callback;
    return $self;
}

# The request's pagi.connection.
sub connection { return $_[0]{connection} }

# How the stream ended: finished, disconnected or failed; undef while it runs.
sub outcome { return $_[0]{outcome} }

# The end: the last body event, then the
# trailers if this request's head declared them (none given is an empty list).
async sub _end {
    my ($self, $trailers) = @_;
    await $self->{send}->({ type => 'http.response.body', body => '', more => 0 });
    return unless $self->{head}->trailers;
    await $self->{send}->({ type => 'http.response.trailers', headers => $trailers // [] });
    return;
}

# The stream ended: the outcome is set, then each on_close callback runs,
# in order, waited for; one that dies is warned about, and the rest run.
async sub _ended {
    my ($self, $outcome) = @_;
    $self->{outcome} = $outcome;
    for my $callback (@{ $self->{on_close} }) {
        my $ok = eval { await Future->wrap($callback->($self)); 1 };
        warn "on_close callback died: $@" unless $ok;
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
        $writer->on_close(sub ($writer) { warn 'ended: ', $writer->outcome, "\n" });
        await $writer->write("bytes\n");
        await $writer->write_text("characters, as UTF-8 🌍\n");
        await $writer->pipe_from($source);
    });

=head1 DESCRIPTION

L<PAGI::Response::Stream> makes one for each request and gives it to the
body. You don't build one yourself; to give the body a writer of your own,
subclass this and name it with L<PAGI::Response::Stream/writer_class>.

Each write returns a Future, done once the server has taken the chunk:
await it, and you write no faster than the server takes. Writes made
without waiting go out in the order you made them, as long as you keep
their Futures and await them together:

    await Future->needs_all(map { $writer->write($_) } @chunks);

A write whose Future nobody keeps is lost: Perl drops it unsent, with a
"lost its returning future" warning.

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

=head2 pipe_from

    await $writer->pipe_from($source);

Writes each chunk a source gives, until it gives C<undef>. The source is any
object with C<next_chunk>, returning bytes or a Future of them; each chunk
is written, and waited for, before the next is asked for. Empty chunks are
skipped. The source should be the request's own: a client leaving cancels
the Future C<next_chunk> returned.

If the source has a C<close> method, it is called once when the stream
ends, however it ends, and whether or not the source had given its last
chunk. It is given the L</outcome>, C<< $source->close($outcome) >>:
C<finished>, C<disconnected> or C<failed>. A source may ignore it; one
that needs to can commit on C<finished> and roll back otherwise. It is
called as an C<on_close> callback is, after the outcome is set, and may
return a Future, which is waited for. A source without one is left alone.
WSGI (PEP 3333), Rack and PSGI give a response body the same optional
C<close>, and pass it nothing; we pass the outcome.

=head2 on_close

    $writer->on_close(sub ($writer) { ... });

Cleanup, run once the stream has ended: after the end was sent, after the
client left, or after the body died. Not if something cancels C<call>'s
Future: nothing after that point runs. To time a stream out, abort the
connection instead (L<PAGI::Response::Stream/TIMING OUT A STREAM>).
Callbacks run in
the order given, and each may return a Future, which is waited for before
the next runs. One that dies is warned about, and the rest still run.
C<call> returns, or dies, after them. Register them before the body's first
C<await>, so they're in place whatever happens next.

=head2 connection

    my $connection = $writer->connection;

The request's C<pagi.connection>
(L<PAGI::Spec::Www/Connection State>): whether the client is still there,
and why it left. For a writer of your own, given by
L<PAGI::Response::Stream/writer_class>, that needs to know.

=head2 outcome

    my $how = $writer->outcome;

How the stream ended: C<finished>, C<disconnected> or C<failed>
(L<PAGI::Response::Stream/HOW A STREAM ENDS>). C<undef> while the body
runs; set before the C<on_close> callbacks run.

=head1 SEE ALSO

L<PAGI::Response::Stream>

=cut

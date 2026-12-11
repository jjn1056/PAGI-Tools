package PAGI::Request::BodyStream;

use v5.24;
use warnings;
use Carp ();
use Future ();
use Future::AsyncAwait;
use PAGI::Exception::ClientDisconnect ();

sub new {
    my ($class, %args) = @_;
    Carp::croak('BodyStream requires a receive coderef') unless ref $args{receive} eq 'CODE';
    return bless { receive => $args{receive}, connection => $args{connection} }, $class;
}

sub next_chunk {
    my ($self) = @_;
    return Future->fail(@{ $self->{failure} }) if $self->{failure};
    return Future->new->cancel if $self->{cancelled};
    return Future->fail('A body stream read is already pending') if $self->{reading};
    return Future->done(undef) if $self->{done};

    $self->{reading} = 1;
    my $read = $self->_read_chunk;
    $read->on_done(sub { delete $self->{reading} });
    $read->on_fail(sub { $self->{failure} = [@_] });
    $read->on_cancel(sub { $self->{cancelled} = 1 });
    return $read;
}

async sub _read_chunk {
    my ($self) = @_;
    while (!$self->{done}) {
        my $event = await $self->{receive}->();
        my $kind = defined $event ? ($event->{type} // '') : 'http.disconnect';
        if ($kind eq 'http.disconnect') {
            my $connection = $self->{connection};
            my $reason = defined $connection ? $connection->disconnect_reason : undef;
            die PAGI::Exception::ClientDisconnect->new(reason => $reason);
        }
        Carp::croak("unexpected request-body event '$kind' on http scope") unless $kind eq 'http.request';
        $self->{done} = 1 unless $event->{more};
        my $bytes = $event->{body} // '';
        next unless length $bytes;
        return $bytes;
    }
    return undef;
}

1;

__END__

=head1 NAME

PAGI::Request::BodyStream - Pull HTTP request body bytes from a PAGI receive callback

=head1 SYNOPSIS

    my $stream = $request->body_stream;
    while (defined(my $chunk = await $stream->next_chunk)) {
        $digest->add($chunk);
    }

=head1 METHODS

=head2 new

    my $stream = PAGI::Request::BodyStream->new(receive => $receive);

Use L<PAGI::Request/body_stream> when you have a request. An HTTP app
that owns the receive callback can construct a reader directly. The
optional C<connection> supplies the disconnect reason for a truncated body.

=head2 next_chunk

Returns a Future for the next nonempty byte string. Chunks can split a
line or a multibyte character. Await one pull at a time. The reader skips
empty intermediate events. C<undef> means the reader received the final
body event and has delivered all its bytes.

A disconnect before that event fails the read with
L<PAGI::Exception::ClientDisconnect>, even on the first pull. A receive
failure propagates to the caller. See L<PAGI::Request/Detecting an
interrupted upload> for an example. Cancelling a pending
pull cancels the outstanding receive. After failure or cancellation,
subsequent pulls report the same outcome.

=head1 COOKBOOK

For an upload limit shared by raw and buffered reads, see
L<PAGI::Middleware::BodyLimit> and F<examples/middleware/body-limit.pl>.

=head2 Supply a receiver in a parser test

Give the reader a small queue of PAGI events to test a record split
across two reads. This receiver needs no server or request object:

    use Future ();
    use PAGI::Request::BodyStream;

    my @events = (
        { type => 'http.request', body => '{"id":', more => 1 },
        { type => 'http.request', body => "42}\n", more => 0 },
    );
    my $reader = PAGI::Request::BodyStream->new(receive => sub {
        die 'read past final event' unless @events;
        return Future->done(shift @events);
    });

Pass C<$reader> to the parser under test. To exercise an interrupted
record, replace the second event with C<< { type => 'http.disconnect' } >>.
The next pull then fails with L<PAGI::Exception::ClientDisconnect>.

=head2 Give a body reader to your own consumer

When your parser or storage code only needs bytes, have it accept a
reader with C<next_chunk>. For example, this copies an upload to an
application-supplied sink whose C<write> returns a Future:

    async sub copy_upload ($reader, $sink) {
        my $written = 0;
        while (defined(my $bytes = await $reader->next_chunk)) {
            await $sink->write($bytes);
            $written += length $bytes;
        }
        return $written;
    }

    my $written = await copy_upload($req->body_stream, $sink);

Awaiting the write lets the sink finish with each chunk before the next
pull. If the sink stages an upload, commit it after C<copy_upload>
succeeds and discard the partial upload on failure. A parser can use the
same interface: F<examples/request/ndjson.pl> assembles records that
span chunks and awaits the consumer for each record.

=cut

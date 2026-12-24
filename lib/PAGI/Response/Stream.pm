package PAGI::Response::Stream;

use v5.24;
use warnings;
use parent 'PAGI::Response';
use Carp ();
use Future::AsyncAwait;
use Scalar::Util ();
use PAGI::Response::Stream::Producer;
use PAGI::Response::Writer;

# Whether trailers follow is worked out before the headers, as the start
# declares it.
sub prepare {
    my ($self, $args) = @_;
    $self->{has_trailers} = $self->prepare_has_trailers($args);
    return $self->SUPER::prepare($args);
}

# Trailers follow if you say so.
sub prepare_has_trailers {
    my ($self, $args) = @_;
    return $args->{has_trailers} ? 1 : 0;
}

sub prepare_body {
    my ($self, $args) = @_;
    my $body = $args->{body};
    return PAGI::Response::Stream::Producer->from_code($body) if ref $body eq 'CODE';
    return $body if Scalar::Util::blessed($body) && $body->can('produce');
    Carp::croak('body must be a producer callback or an object with a produce method');
}

# A streaming body has no calculated Content-Length.
sub prepare_headers {
    my ($self, $args, %prepared) = @_;
    return $self->SUPER::prepare_headers($args, %prepared, body => undef);
}

# The class of the writer the body is given. A subclass names its own.
sub writer_class { return 'PAGI::Response::Writer' }

# The bytes write_item writes for an item: here, the item as it is. A
# format overrides this.
sub format_item {
    my ($self, $item) = @_;
    return $item;
}

sub start {
    my ($self, $head, $scope) = @_;
    my $body = $self->body;
    # Streaming is what this request gets, so its trailers are declared now,
    # on its head; a subclass that answers some other way never gets here.
    $head->declare_trailers if $self->has_trailers;
    return async sub {
        my ($send) = @_;
        my $writer = $self->writer_class->new(
            response   => $self,
            head       => $head,
            send       => $send,
            connection => $scope->{'pagi.connection'},
        );
        await $writer->run_body($body);
        return;
    };
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Stream - a response whose body is written as it's made

=head1 SYNOPSIS

Like every L<PAGI::Response>, a stream can be served directly as a PAGI
application. The server gets the callable through C<to_app>.

    use v5.40;
    use utf8;   # the characters in this file are characters, not bytes
    use Future::AsyncAwait;
    use Future::IO;
    use PAGI::Response::Stream;

    my $app = PAGI::Response::Stream->new(
        content_type => 'text/plain; charset=utf-8',
        body         => async sub ($writer) {
            for my $n (1 .. 3) {
                await $writer->write_text("Line $n of 3 ✔\n");
                last if $n == 3;
                await Future::IO->sleep(1);
                last unless $writer->is_connected;
            }
        },
    );

    $app;

A stream body is a producer object with a C<produce($writer)> method.
For a simple stream like the one above, you can pass a subref as C<body>.
Stream wraps it in a producer whose C<produce> method calls the subref
with the writer.

Here the producer owns a feed subscription. Passing the object as C<body>
lets it supply its own C<close($outcome)> method to unsubscribe, even if
the client disconnects before C<produce> starts. Its synchronous C<stop>
wakes a pending C<next> with C<undef>.

    package Feed::Follower {
        use v5.40;
        use Future::AsyncAwait;

        sub new ($class, $feed) {
            return bless { feed => $feed, subscription => $feed->subscribe }, $class;
        }

        async sub produce ($self, $writer) {
            my $sub = $self->{subscription};
            $self->{registration} = $writer->connection->on_end(sub { $sub->stop });
            while ($writer->is_connected) {
                my $message = await $sub->next;
                last unless $writer->is_connected && defined $message;
                await $writer->write_text("$message\n");
            }
        }

        async sub close ($self, $outcome) {
            $self->{registration}->remove if $self->{registration};
            $self->{feed}->unsubscribe($self->{subscription});
        }
    }

    sub follow_feed ($feed) {
        return PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            body         => Feed::Follower->new($feed),
        );
    }

=head1 DESCRIPTION

A L<PAGI::Response> whose body is sent a chunk at a time, as it's made:
for a response whose length isn't known before it starts, or that never
ends by itself (a feed). Like Starlette's C<StreamingResponse>.

The body is a producer. A callback or an object's C<produce> method gets
a L<PAGI::Response::Writer> and writes the chunks.

C<call> runs the body until it returns, and returning ends the stream: the
last body event goes, then the trailers if you declared them. The start goes
with the first write, so a body that dies before writing anything leaves the
server free to answer with its 500.

Check C<< $writer->is_connected >> before doing more work. Use
C<on_end> to wake a private subscription. A brief pause can finish.
To interrupt a longer pause, use L<PAGI::Utils/elapsed> with one end
signal outside the loop.
Await required work directly and give it a timeout. A pending write
still belongs to the producer after disconnect. Its middleware can fail
even after the client received the chunk. A fresh send after an
abnormal end fails with C<pagi.disconnected>.

F<examples/response/stream.pl> serves each of these: lines as they're made,
a file relayed with its digest and length as trailers, NDJSON, and a feed
that runs until the client leaves, or is given up on.

=head1 PRODUCER INTERFACE

When you pass a subref as C<body>, Stream wraps it in a producer object
that calls the subref with the writer.

Any Perl object can serve as a producer if it implements the required
C<produce($writer)> method to write the body. It can also implement
the optional C<close($outcome)> method to clean up when the stream ends.

C<produce>, C<close>, C<next_chunk> and C<next_item> each return a Future.
Use C<async sub> or return another asynchronous operation's Future directly.
The same rule applies to a C<body> callback. C<format_item> and the
C<prepare_*> methods run synchronously.

=head2 produce($writer) (required)

The stream gives the producer a fresh L<PAGI::Response::Writer> for
each request. Write through it and return a L<Future> that completes
when all the writes are done. The usual way to do that is with
C<async sub produce>, which returns the Future for you. Here a log
reader supplies lines from a finite file and gives C<undef> at end of input.

    async sub produce ($self, $writer) {
        while ($writer->is_connected) {
            my $line = await $self->{log}->next_line;
            last unless $writer->is_connected && defined $line;
            await $writer->write_text($line);
        }
        return;
    }

Awaiting each write lets the server set the pace. To finish early, return
from the async method. The writer sends the final body event and any
declared trailers when the Future succeeds and the connection is still
open. A failed Future or an exception fails the request. A producer must
join every write it starts, including after a sibling failure. For a
bounded batch see L<PAGI::Response::Writer/DESCRIPTION>.

=head2 close($outcome) (optional)

Use C<close> to release a resource the producer owns. The writer calls
it once per stream, even if the
client disconnected before C<produce> could start. C<$outcome> is
C<finished>, C<disconnected>, or C<failed> (see L</HOW A STREAM ENDS>).
Return a Future even for immediate cleanup. An C<async sub close> does this for you.
A cleanup error fails the application after success or disconnect. If
production failed independently, the writer warns about cleanup and
preserves the original error.
The producer owns the sources it pipes. Release each acquired source
once even when an earlier release fails. Tolerate a call before acquisition.
For cancellation of the request Future itself, see L</TIMING OUT A STREAM>.

=head2 When cleanup starts

The writer takes responsibility for cleanup when C<run_body> receives
the producer. If the client has already disconnected at that point, the
writer skips C<produce> and still calls C<close('disconnected')>.

A conditional response can take a different path. If C<start> sets a
304 status and returns C<undef>, the response sends the 304 without
creating a writer. Neither C<produce> nor C<close> runs. When possible,
open the cursor inside C<produce> so a cache hit opens nothing. If a
framework opens a cursor before choosing the response, it owns cleanup
on any path that bypasses the writer.

A producer that already holds an open cursor or subscription belongs to
one request. To reuse a response, keep each request's resources
local to its callback and release them there. A producer storing a
subscription on itself should be created afresh for each request.

=head1 CONSTRUCTOR ARGUMENTS

As L<PAGI::Response>'s, with these differences.

=over 4

=item body

Required. Pass a producer object or a callback that receives the writer.
See L</PRODUCER INTERFACE>.

C<< $response->body >> returns the prepared producer object. Construction
reads no data. See L</PULL OR PUSH> for examples of piping a byte source
and handing over a producer that owns a cursor.

=item has_trailers

Set this to true to declare trailers when the response starts. In the
body callback, pass an arrayref of name/value pairs to
L<PAGI::Response::Writer/set_trailers>. Declaring trailers without setting
any sends an empty list.

The stream sends trailers after the body returns successfully and the final
body event has been sent. If the body dies or that final body send fails,
the stream skips the trailers. Even after a successful return, the client
can disconnect before it receives them.

Trailers carry what's only known once the body has been sent, such as a
checksum of it, or its length. A digest goes in C<Content-Digest>
(RFC 9530), which is made to be sent as a trailer. The length goes in a
field of your own, because Content-Length can't be a trailer (RFC 9110,
6.5.1):

    use Digest::SHA ();

    my $response = PAGI::Response::Stream->new(
        has_trailers => 1,
        body         => async sub ($writer) {
            my ($sha, $length) = (Digest::SHA->new(256), 0);
            await $writer->pipe_from($source, via => sub ($bytes) {
                $sha->add($bytes);
                $length += length $bytes;
                return $writer->write($bytes);
            });
            return unless $writer->is_connected;
            $writer->set_trailers([
                ['content-digest', 'sha-256=:' . $sha->b64digest . '=:'],
                ['x-body-length',  $length],
            ]);
        },
    );

To end early, set any trailers you want to send and return. On a 204 or
304 the server drops them, as it drops the body.

=item headers

As L<PAGI::Response>'s, except that no Content-Length is worked out: a
stream's length isn't known. One you give is sent as given.

=back

=head1 METHODS

=head2 start

    my $sender = $response->start($head, $scope);

L<PAGI::Response/start>, for a stream; C<call> is L<PAGI::Response>'s. What
it returns runs the body with a new writer, then sends the end. The start
goes with the first write, or with the end. If the client has already left,
the writer skips C<produce> and runs cleanup with C<disconnected>. The
client receives nothing. No fallback start or empty body goes through middleware
after a read that finishes too late. The first write awaits the start and
then the data send. A failure of either reaches the producer. If a send or
the producer fails, the writer awaits the producer's optional close before
C<call> returns or dies. Explicitly cancelling C<call>'s Future can interrupt
cleanup. See
L</TIMING OUT A STREAM>.

=head2 writer_class

    sub writer_class { 'My::Writer' }   # a subclass of PAGI::Response::Writer

The class of the writer the body is given: L<PAGI::Response::Writer> here.
A subclass of Stream names a subclass of the writer to change how writing
works. Stream calls L<PAGI::Response::Writer/new> once per request,
then calls L<PAGI::Response::Writer/run_body> with the prepared body.
See L</SUBCLASSING>.

=head2 format_item

    sub format_item ($self, $item) { ...; return $bytes }

The bytes L<PAGI::Response::Writer/write_item> writes for an item: here,
the item as it is. A format overrides it; see L</SUBCLASSING>.

=head2 prepare_body

Returns the object that will produce the stream. A subclass can return any
object implementing the L</PRODUCER INTERFACE>.

For a callback, L<PAGI::Response::Stream::Producer> supplies the object.
A subclass can prepare an array or an item cursor with
L<PAGI::Response::Stream::Producer/from_items>.

=head2 prepare_has_trailers

    my $declared = $response->prepare_has_trailers($args);

Whether trailers follow: C<has_trailers>, as true or false. It's worked out
before the headers, and a subclass extends it the way it extends any other
C<prepare_*> step (L<PAGI::Response/prepare>).

=head2 prepare_headers

Uses L<PAGI::Response>'s headers and preserves an explicit Content-Length.
The stream supplies no calculated length.

=head1 PULL OR PUSH

For a byte source opened per request, see L</Pipe a byte source>.

If a framework hands you an already-open cursor, put it in a producer
object. Here each row is formatted by L<Text::CSV> and written as UTF-8.
The producer can close the cursor even when C<produce> is skipped:

    package ReportRows {
        use v5.40;
        use Encode ();
        use Future::AsyncAwait;
        use Text::CSV ();

        sub new ($class, %args) { return bless { cursor => $args{cursor} }, $class }

        async sub produce ($self, $writer) {
            my $csv = Text::CSV->new({ binary => 1, auto_diag => 2, eol => "\r\n" });
            while ($writer->is_connected) {
                my $row = await $self->{cursor}->next_row;
                last unless $writer->is_connected && defined $row;
                $csv->combine(@$row);
                await $writer->write(Encode::encode('UTF-8', $csv->string));
            }
            return;
        }

        async sub close ($self, $outcome) { $self->{cursor}->finish }
    }

    PAGI::Response::Stream->new(
        content_type => 'text/csv; charset=utf-8',
        filename     => 'report.csv',
        body         => ReportRows->new(cursor => $cursor),
    );

C<close> receives C<finished>, C<disconnected>, or C<failed>. The writer
awaits its Future. Here the cursor finishes synchronously. If C<finish>
itself returns a Future, await it inside C<close>. A response holding an
open cursor belongs to one request.

=head1 HOW A STREAM ENDS

The writer sets C<outcome> before calling the producer's C<close>.

    How it ended                        outcome       call
    ----------------------------------  ------------  ------------------------------
    the body returned                   finished      returns after the last send
    producer stopped on disconnect      disconnected  returns after cleanup
    a send failed on disconnect         disconnected  propagates pagi.disconnected
    independent producer or send error  failed        dies with the error

The writer skips automatic final events once it knows the scope ended.
It awaits a send already underway. Middleware can still report an
independent failure, such as an audit error, after the client leaves.

=head1 UTF-8

A stream sends bytes, as every response does (L<PAGI::Response/UTF-8>), and
the writer has a way in for each kind of value:

    use utf8;
    use Encode ();

    body => async sub ($writer) {
        await $writer->write_text("Grüße, 🌍\n");                    # characters, sent as UTF-8
        await $writer->write(Encode::encode('UTF-8', "Grüße\n"));   # the same, encoded yourself
        await $writer->write($bytes_from_a_file);                   # bytes, as they are
    },

=over 4

=item *

C<write> sends bytes as given. Given characters, it refuses any above 255 at
the send, but the ones below go out as single bytes: C<write("Grüße")> sends
Latin-1, which a UTF-8 client shows as garbage. Use C<write_text> for text.

=item *

C<format_item> returns bytes, so a format encodes there:
L<PAGI::Response::NDJSON> does, and so does the CSV example under
L</SUBCLASSING>, whose items are characters.

=item *

By default, C<pipe_from> forwards bytes unchanged. A C<via> callback
receives the same bytes. A character can span two chunks.

=item *

Stream adds no charset to the type, as L<PAGI::Response::Text> does: give
one, C<< content_type => 'text/plain; charset=utf-8' >>.
For another encoding, see L</Stream text in Windows-1252>.

=back

Text from the request, a query string say, arrives as bytes: decode it
before you treat it as characters. F<examples/response/stream.pl> takes a
message from the query string through to C<write_text>.

=head1 COOKBOOK

=head2 Supply a known Content-Length

If you already know how many bytes a stream will send, pass that count in
C<headers>. For example, an export might store the encoded byte length
alongside its records. This helper accepts either an array reference or
a C<next_item> cursor for that export:

    use v5.40;
    use PAGI::Response::NDJSON;

    sub export_response ($items, $encoded_bytes) {
        return PAGI::Response::NDJSON->new(
            items   => $items,
            headers => ['Content-Length' => $encoded_bytes],
        );
    }

For NDJSON, count the UTF-8 bytes for each encoded JSON value plus its
trailing newline, including the last one. The count must describe the
same records and encoding this request will send. When the length is
unknown, omit the header and let the records stream as they arrive.

=head2 Pipe a byte source

For a report already encoded as CSV, let the producer open the source
only if the request needs a body. Each export owns its own source.

    package CSVExport {
        use v5.40;
        use Future;
        sub new ($class, $reports) { bless { reports => $reports }, $class }
        sub produce ($self, $writer) {
            $self->{source} = $self->{reports}->open_csv_source;
            return $writer->pipe_from($self->{source});
        }
        sub close ($self, $outcome) {
            return Future->done unless my $source = delete $self->{source};
            return $source->close($outcome);
        }
    }

    PAGI::Response::Stream->new(body => CSVExport->new($reports));

C<pipe_from> borrows the source. It calls C<next_chunk> until EOF and
awaits each write before reading more. It leaves the stream open so a
producer can set trailers. See the C</download> route in
F<examples/response/stream.pl> and L<PAGI::Response::Writer/pipe_from>.

=head2 One source or several

In F<examples/response/stream.pl> compare C</feed> and C</manual>. Both
subscribe in C<produce> and unsubscribe in C<close>. C</manual> shows
the loop that C<pipe_from> handles for C</feed>. To inspect each chunk
as you write it, pass C<via> as in C</download>. Write the loop yourself
when you need to decide when to stop reading.

The C</combined> producer records each part as soon as it opens. If
opening the second fails, C<close> still has the first. Each pipe stops
at EOF and leaves the writer ready for the next part. For a bounded
batch of writes see C</batch> and L<PAGI::Response::Writer/DESCRIPTION>.

=head2 Stream a child process

F<examples/response/process-report.pl> makes one producer per request.
It starts the child in C<produce> and returns
C<< $writer->pipe_from($self) >>. Its C<next_chunk> reads the child's
stdout without blocking. If the client leaves before EOF, an C<on_end>
callback asks the child to stop. Closing the pipe wakes the reader.
The producer's C<close> awaits C<< Future::IO->waitpid($pid) >> on
both paths. The example loads C<Future::IO::Impl::IOAsync> for that operation.

=head2 Set a header from an export cursor

Suppose a report cursor supplies encoded rows through C<next_chunk> and
its C<total_count> method returns a Future for the row count. This
producer owns the cursor and can set the count before it writes any rows,
including when the count is zero.

    package ReportExport {
        use v5.40;
        use Future::AsyncAwait;

        sub new ($class, $cursor) { bless { cursor => $cursor }, $class }

        async sub produce ($self, $writer) {
            my $cursor = $self->{cursor};
            my $count = await $cursor->total_count;
            return unless $writer->is_connected;
            $writer->head->set('x-total-count', $count);
            await $writer->pipe_from($cursor);
        }

        sub close ($self, $outcome) {
            return $self->{cursor}->close($outcome);
        }
    }

    my $response = PAGI::Response::Stream->new(body => ReportExport->new($cursor));

See L<PAGI::Response::Writer/head> for when to edit headers and
L</When cleanup starts> for ownership of an already-open cursor.

=head2 Stream text in Windows-1252

C<write_text> always encodes characters as UTF-8. To stream text in
Windows-1252, use the same charset for the Content-Type header and for
L<Encode>, then pass the encoded bytes to C<write>.

    use v5.40;
    use utf8;
    use Encode ();
    use Future::AsyncAwait;
    use PAGI::Response::Stream;

    my $charset = 'windows-1252';
    my $response = PAGI::Response::Stream->new(
        content_type => "text/plain; charset=$charset",
        body => async sub ($writer) {
            my $line = "Tickets cost €20.\n";
            await $writer->write(Encode::encode($charset, $line, Encode::FB_CROAK));
        },
    );

The client receives C<Content-Type: text/plain; charset=windows-1252>
and the euro sign as the single byte C<0x80>.

=head2 Clean up after one request

A report counts as completed only when its final send succeeds. Give each
request a producer that holds its own slot and releases it in C<close>.
If the client leaves before production starts, the writer still closes it.

    use v5.40;
    use PAGI::Response::Stream;

    package Report {
        use Future::AsyncAwait;

        sub new ($class, $counts) {
            ++$counts->{active};
            return bless { counts => $counts }, $class;
        }

        async sub produce ($self, $writer) {
            for my $row (1 .. 3) {
                await $writer->write_text("Row $row\n");
            }
        }

        async sub close ($self, $outcome) {
            --$self->{counts}{active};
            ++$self->{counts}{completed} if $outcome eq 'finished';
        }
    }

    my $counts = { active => 0, completed => 0 };
    sub report_response () {
        return PAGI::Response::Stream->new(body => Report->new($counts));
    }

Use this producer on the streaming path described in L</When cleanup starts>.

=head2 Handle an interrupted report at the application boundary

Suppose an abandoned preview has a private draft to discard. Pass the
response's C<call> Future and an async discard callback to C<serve_report>.
Only the application that owns the draft can decide that deleting it
finishes the job. Let cleanup failures and other errors reach the caller.

    use v5.40;
    use Future::AsyncAwait;

    async sub serve_report ($work, $discard) {
        return await $work->catch(
            'pagi.disconnected' => async sub ($message, $category, $reason, @details) {
                await $discard->();
                return;
            },
        );
    }

Use this outside any transaction that commits on a normal return. For
resources needed on every exit use the producer's C<close> instead.

=head2 Log disconnects for a stream subclass

Register a synchronous C<on_end> observer on the request's connection
to log the transport reason. Registering before C<run_body> also catches a
client that left before the producer could start.

    package Reports::Writer {
        use v5.40;
        use parent 'PAGI::Response::Writer';

        sub run_body ($self, $body) {
            $self->connection->on_end(sub ($reason, $detail) {
                warn "Report stream disconnected: $reason\n" if defined $reason;
            });
            return $self->SUPER::run_body($body);
        }
    }

    package Reports::Stream {
        use parent 'PAGI::Response::Stream';
        sub writer_class { 'Reports::Writer' }
    }

A body callback can register the same observer through C<< $writer->connection >>.
The connection invokes it when the scope ends. Put asynchronous cleanup in a
producer's C<close>, where the writer can await it.

=head1 TIMING OUT A STREAM

    use PAGI::Utils qw(abort_after);

    await abort_after($scope->{'pagi.connection'}, 30, sub {
        $response->call($scope, $receive, $send);
    });

L<PAGI::Utils/abort_after> ends the connection after 30 seconds.
That wakes a reader listening for C<on_end>. Pending sends and cleanup
can still finish. See C</feed-10s> in F<examples/response/stream.pl>.

Explicitly cancelling C<call>'s Future stops the request at its current
C<await>. That can prevent cleanup from starting or interrupt a pending close.

=head1 A BODY THAT RUNS UNTIL THE CLIENT LEAVES

Give each client its own subscription. In F<examples/response/stream.pl>,
C<next_chunk> yields the greeting first, then the published messages as
UTF-8 lines. C<close($outcome)> unsubscribes. The per-request producer
acquires the subscription before the greeting and releases it in C<close>.

Run this example with C<--workers 1> so C</publish> and C</feed> use
the same subscription list. With several workers or hosts, publish each
message to a shared topic and let each worker deliver it to its own
subscribers.

    sub produce ($self, $writer) {
        my $sub = $self->{subscription} = $self->{feed}->subscribe;
        $self->{registration} = $writer->connection->on_end(sub { $sub->stop });
        return $writer->pipe_from($sub);
    }

    async sub close ($self, $outcome) {
        return unless my $subscription = delete $self->{subscription};
        $self->{registration}->remove;
        await $subscription->close($outcome);
    }

Here C<stop> wakes this subscription's pending read with C<undef>.
Clear its waiting state first, since the reader can resume immediately.
If your source can wait forever, provide a wakeup or a deadline.
C<pipe_from> never calls C<stop> on a borrowed source. An issued greeting settles before
cleanup, including when middleware reports a failure. Other clients keep their own
subscriptions. Give cleanup a timeout if it could hang, since the response
waits for it to finish.

=head1 A SOURCE THAT CAN'T WAIT

Awaiting each write is how a body keeps pace with the client: a write the
server can't take yet waits (L<PAGI::Spec/"Send Completion Contract">).
That suits a body that makes its data. A source that pushes data on its own
schedule, readings from a sensor say, can't wait: the readings keep coming,
and one the client is too slow for is better skipped than queued.

The request handler passes its scope and a sensor subscription to
C<sensor_response>. The subscription's C<next> method returns a Future
that yields the next reading, or C<undef> when the feed ends. This
private subscription's C<stop> wakes C<next> even while paused. The body
checks the transport from the scope before writing each reading.

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response::Stream;

    sub sensor_response ($scope, $sensor) {
        $scope->{'pagi.connection'}->on_end(sub { $sensor->stop });
        my $transport = $scope->{'pagi.transport'};    # absent on some servers
        return PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            body         => async sub ($writer) {
                while ($writer->is_connected) {
                    my $reading = await $sensor->next;
                    last unless $writer->is_connected && defined $reading;
                    # Skip a reading while the client is behind.
                    next if $transport && $transport->buffered_amount > 32_768;
                    await $writer->write_text("$reading\n");
                }
            },
        );
    }

For a CPAN module intended to work across servers, allow for
C<pagi.transport> to be absent. When the handle is present, every server
must provide C<buffered_amount>. That makes it a portable way to decide
whether to skip the current reading.

When your server supports watermark callbacks and the sensor subscription
can pause and resume delivery, use this C<body> in C<sensor_response>:

    body => async sub ($writer) {
        $transport->on_high_water(sub { $sensor->pause });
        $transport->on_drain(sub { $sensor->resume });

        while ($writer->is_connected) {
            my $reading = await $sensor->next;
            last unless $writer->is_connected && defined $reading;
            await $writer->write_text("$reading\n");
        }
    },

The server pauses the subscription when backpressure engages and resumes
it when the buffer drains below the low watermark. Here the sensor lasts
for the whole stream, so you can ignore both registrations. If you switch
sources, save each return value and call C<remove> on both before releasing
the old source. See L<PAGI::Spec::Www/Backpressure callbacks>.

=head1 SUBCLASSING

A format whose body is a run of items overrides C<format_item>, and the body
writes items. L<PAGI::Response::NDJSON> is one, shipped; here is another, rows
of CSV. L<Text::CSV> quotes the fields and terminates each record. Each
call to C<format_item> encodes one record for the writer.

    use v5.40;
    use Future::AsyncAwait;

    package CSV::Rows {
        use parent 'PAGI::Response::Stream';
        use Encode ();
        use Text::CSV ();

        sub default_content_type { 'text/csv; charset=utf-8' }

        sub format_item ($self, $row) {
            my $csv = $self->{csv} //= Text::CSV->new({ binary => 1, auto_diag => 2, eol => "\r\n" });
            $csv->combine(@$row);
            return Encode::encode('UTF-8', $csv->string);
        }
    }

    my $response = CSV::Rows->new(body => async sub ($writer) {
        await $writer->write_item(['id', 'name']);
        await $writer->write_item([1, 'Lovelace, Ada']);  # 1,"Lovelace, Ada"
    });

To accept rows through a C<rows> argument, add this to C<CSV::Rows>.
L<PAGI::Response::Stream::Producer/from_items> prepares a producer that sends
each row through C<write_item>, using the same C<format_item> as above.

        use PAGI::Response::Stream::Producer ();

        sub prepare_body ($self, $args) {
            return $self->SUPER::prepare_body($args) unless exists $args->{rows};
            return PAGI::Response::Stream::Producer->from_items($args->{rows});
        }

    my $response = CSV::Rows->new(
        rows     => [['id', 'name'], [1, 'Lovelace, Ada']],
        filename => 'orders.csv',
    );

You can also pass a cursor that implements C<next_item> as C<rows>. For a
cursor with its own protocol, such as C<next_row>, see the producer in
L</PULL OR PUSH>. L<PAGI::Response::NDJSON> uses C<from_items> for its
C<items> argument.

To change how the body writes, name a writer of your own with
C<writer_class>. This subclass uses a boolean return to stop a loop.

    package Polite::Writer {
        use v5.40;
        use parent 'PAGI::Response::Writer';

        # Check before starting another write.
        async sub write ($self, $bytes) {
            return 0 if defined $self->connection->disconnect_reason;
            await $self->SUPER::write($bytes);
            return 1;
        }
    }

    package Polite::Stream {
        use v5.40;
        use parent 'PAGI::Response::Stream';
        sub writer_class { 'Polite::Writer' }
    }

For arguments of your own, extend C<prepare> or the step for the argument,
as for any L<PAGI::Response>.

Overlapping writes, made without waiting for each, need a server that sends
events in the order they were made (L<PAGI::Spec::Www>), and their Futures
kept and awaited together; see L<PAGI::Response::Writer/DESCRIPTION>.

=head1 SEE ALSO

L<PAGI::Response::Writer>, L<PAGI::Response::Stream::Producer>, L<PAGI::Response>

=cut

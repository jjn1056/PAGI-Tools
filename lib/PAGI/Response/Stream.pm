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
                await Future::IO->sleep(1);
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
the client disconnects before C<produce> starts.

    package Feed::Follower {
        use v5.40;
        use Future::AsyncAwait;

        sub new ($class, $feed) {
            return bless { feed => $feed, subscription => $feed->subscribe }, $class;
        }

        async sub produce ($self, $writer) {
            while (defined(my $message = await $self->{subscription}->next)) {
                await $writer->write_text("$message\n");
            }
        }

        sub close ($self, $outcome) {
            $self->{feed}->unsubscribe($self->{subscription});
            return;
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

A client that leaves cancels the body, at the C<await> it's waiting on: the
Future it was waiting for is cancelled too, and code after that C<await>
never runs. A loop with no C<await> in it isn't stopped until it awaits. A
write is an C<await> too: once the client has gone, the server sends
nothing and settles the write on a later turn of the event loop, after the
news, so a loop whose only waits are writes stops as well. That takes a
server implementing PAGI core 0.6 or later (L<PAGI::Spec>, "Send Completion
Contract"); on an older one, such a loop runs to its end.

F<examples/response/stream.pl> serves each of these: lines as they're made,
a file relayed with its digest and length as trailers, NDJSON, and a feed
that runs until the client leaves, or is given up on.

=head1 PRODUCER INTERFACE

When you pass a subref as C<body>, Stream wraps it in a producer object
that calls the subref with the writer.

Any Perl object can serve as a producer if it implements the required
C<produce($writer)> method to write the body. It can also implement
the optional C<close($outcome)> method to clean up when the stream ends.

=head2 produce($writer) (required)

The stream gives the producer a fresh L<PAGI::Response::Writer> for
each request. Write through it and return a L<Future> that completes
when all the writes are done. The usual way to do that is with
C<async sub produce>, which returns the Future for you. Here a log
reader supplies lines as they arrive and gives C<undef> at end of input.

    async sub produce ($self, $writer) {
        while (defined(my $line = await $self->{log}->next_line)) {
            await $writer->write_text($line);
        }
        return;
    }

Awaiting each write lets the server set the pace. To finish early, return
from the async method. The writer sends the final body event and any
declared trailers when the Future succeeds and the connection is still
open. A failed Future or an exception fails the request. If the client
disconnects while C<produce> is running, the connection cancels its Future.

=head2 close($outcome) (optional)

Use C<close> to release a resource the producer owns. The writer calls
it once per stream, before other C<on_close> callbacks, even if the
client disconnected before C<produce> could start. C<$outcome> is
C<finished>, C<disconnected>, or C<failed> (see L</HOW A STREAM ENDS>).
Cleanup can return immediately or return a Future that the writer awaits.
A cleanup error produces a warning and the remaining callbacks still run.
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

=for maintainers
Deferred ownership question (2026-12-05). A conditional NDJSON response
with an already-open cursor reproduced this boundary: zero reads and zero
closes on a 304, including when sending the 304 failed. Revisit request-wide
cleanup if a framework has a concrete use case for resources acquired before
response selection. The frequency of this pattern in applications is unknown.

A producer that already holds an open cursor or subscription belongs to
one request. For a reusable response, open the resource inside C<produce>
and register its cleanup with L<PAGI::Response::Writer/on_close> before
the first await.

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
            while (defined(my $chunk = await $source->next_chunk)) {
                $sha->add($chunk);
                $length += length $chunk;
                await $writer->write($chunk);
            }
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
client receives nothing. Middleware wrapping C<$send> can still see the
start and empty body events generated by L<PAGI::Response/call>.
If the producer dies, C<call> propagates its error. In both cases,
C<on_close> callbacks run before C<call> returns or dies. If you cancel
C<call>'s Future, nothing after that point runs, C<on_close> included; see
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
The writer can close the cursor even when C<produce> is skipped:

    package ReportRows {
        use v5.40;
        use Encode ();
        use Future::AsyncAwait;
        use Text::CSV ();

        sub new ($class, %args) { return bless { cursor => $args{cursor} }, $class }

        async sub produce ($self, $writer) {
            my $csv = Text::CSV->new({ binary => 1, auto_diag => 2, eol => "\r\n" });
            while (defined(my $row = await $self->{cursor}->next_row)) {
                $csv->combine(@$row);
                await $writer->write(Encode::encode('UTF-8', $csv->string));
            }
            return;
        }

        sub close ($self, $outcome) { return $self->{cursor}->finish }
    }

    PAGI::Response::Stream->new(
        content_type => 'text/csv; charset=utf-8',
        filename     => 'report.csv',
        body         => ReportRows->new(cursor => $cursor),
    );

C<close> receives C<finished>, C<disconnected>, or C<failed>. If it
returns a Future, the writer waits for cleanup. A response holding an
open cursor belongs to one request.

=head1 HOW A STREAM ENDS

The writer's C<outcome> says, by the time C<on_close> callbacks run:

    How it ended                        outcome       call
    ----------------------------------  ------------  ------------------------------
    the body returned                   finished      returns; the end was sent
    the client left                     disconnected  returns; the body was cancelled
    the body died, or a send it         failed        dies with the error
      awaited failed

After a client leaves, nothing more is sent: no end, and no trailers. A
body that returned is still C<disconnected> when the client leaves while the
end is being sent: the outcome reports the response, not the body.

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

C<pipe_from> relays the source's chunks as bytes, as given.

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
            headers => [['Content-Length', $encoded_bytes]],
        );
    }

For NDJSON, count the UTF-8 bytes for each encoded JSON value plus its
trailing newline, including the last one. The count must describe the
same records and encoding this request will send. When the length is
unknown, omit the header and let the records stream as they arrive.

=head2 Pipe a byte source

Open the source inside the producer. If the client has already left when
the request is handled, the report cursor is never opened.

    PAGI::Response::Stream->new(body => async sub ($writer) {
        my $source = $reports->open_csv_source;
        await $writer->pipe_from($source);
    });

The writer calls C<next_chunk> on the source until it returns C<undef>.
It waits for each write before reading again and calls the source's
optional C<close> when the stream ends. See L<PAGI::Response::Writer/pipe_from>
for the source interface. The C</download> route in F<examples/response/stream.pl>
pipes a file source.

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
            $writer->head->set('x-total-count', $count);
            await $writer->write_chunks($cursor);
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

Register an L<PAGI::Response::Writer/on_close> callback when the body
acquires a resource, before its first C<await>. Here each report occupies
one active slot. The hook releases the slot on all three outcomes and
counts a completed report only after the final send succeeds.

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response::Stream;

    my ($active, $completed) = (0, 0);
    my $response = PAGI::Response::Stream->new(
        body => async sub ($writer) {
            ++$active;
            $writer->on_close(sub ($writer) {
                --$active;
                ++$completed if $writer->outcome eq 'finished';
                return;
            });

            for my $row (1 .. 3) {
                await $writer->write_text("Row $row\n");
            }
        },
    );

A client can leave during the final send, after the producer returns.
See L</HOW A STREAM ENDS> for the outcomes and L</TIMING OUT A STREAM>
for how to trigger cleanup on an application timeout.

=head2 Log disconnects for a stream subclass

To apply the same close behavior to every request served by your stream
class, select a writer with L</writer_class>. Register the callback in
L<PAGI::Response::Writer/run_body> before delegating to the parent. That
also catches a client that left before the producer could start.

    package Reports::Writer {
        use v5.40;
        use parent 'PAGI::Response::Writer';

        sub run_body ($self, $body) {
            $self->on_close(sub ($writer) {
                return unless $writer->outcome eq 'disconnected';
                my $reason = $writer->connection->disconnect_reason;
                warn "Report stream disconnected: $reason\n";
                return;
            });
            return $self->SUPER::run_body($body);
        }
    }

    package Reports::Stream {
        use parent 'PAGI::Response::Stream';
        sub writer_class { 'Reports::Writer' }
    }

The writer runs the producer's optional C<close> first, then the callback
above and any C<on_close> callbacks registered inside C<produce>.

=head1 TIMING OUT A STREAM

To give up on a stream, end the connection: abort it. To the stream that's
the client leaving, so the body is cancelled and the C<on_close> callbacks
run, with C<disconnected>:

    my $timer = Future::IO->sleep(30)->on_done(sub {
        $scope->{'pagi.connection'}->abort('timed out');
    });
    await $response->call($scope, $receive, $send);
    $timer->cancel;

Cancelling C<call>'s Future instead, with a C<wait_any> against a timer
say, cancels the body too, but stops C<call> where it was waiting, so its
C<on_close> callbacks never run. Nothing in PAGI cancels C<call>; only code
of yours can.

=head1 A BODY THAT RUNS UNTIL THE CLIENT LEAVES

A feed, say. Write it as a loop that waits on a subscription of the body's
own, so a client leaving cancels only its own wait, and clean up in
C<on_close>:

    body => async sub ($writer) {
        my $subscription = $feed->subscribe;
        $writer->on_close(sub ($writer) { $feed->unsubscribe($subscription) });
        await $writer->write("Following the feed\n");   # the client has the headers now
        while (1) {
            my $message = await $subscription->next;
            await $writer->write_text("$message\n");
        }
    },

Don't wait on a Future other requests share: the client leaving cancels
it, for all of them. The body's own subscription is what the cancel should
reach. The same goes for a source given to
L<PAGI::Response::Writer/pipe_from>.

Cleanup is yours to keep short: C<call> waits for it, and a cleanup that
might hang should limit itself, with
C<< Future->wait_any($stopped, Future::IO->sleep(5)) >> for example.
C<defer> and C<finally> blocks in the body run on a cancel too, but both
are still experimental in Perl.

=head1 A SOURCE THAT CAN'T WAIT

Awaiting each write is how a body keeps pace with the client: a write the
server can't take yet waits (L<PAGI::Spec/"Send Completion Contract">).
That suits a body that makes its data. A source that pushes data on its own
schedule, readings from a sensor say, can't wait: the readings keep coming,
and one the client is too slow for is better skipped than queued.

The request handler passes its scope and a sensor subscription to
C<sensor_response>. The subscription's C<next> method returns a Future
that yields the next reading, or C<undef> when the feed ends. The body
checks the transport from the scope before writing each reading.

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response::Stream;

    sub sensor_response ($scope, $sensor) {
        my $transport = $scope->{'pagi.transport'};    # absent on some servers
        return PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            body         => async sub ($writer) {
                while (defined(my $reading = await $sensor->next)) {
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

        while (defined(my $reading = await $sensor->next)) {
            await $writer->write_text("$reading\n");
        }
    },

The server pauses the subscription when backpressure engages and resumes
it when the buffer drains below the low watermark. See
L<PAGI::Spec::Www/Transport Flow Control>.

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
C<writer_class>. Say you want the body to learn the client has gone from
C<write> itself, rather than be cancelled at its next C<await>:

    package Polite::Writer {
        use v5.40;
        use parent 'PAGI::Response::Writer';

        # False once the client has gone, rather than waiting to be cancelled.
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
events in the order they were made (PAGI::Spec::Www 0.7), and their Futures
kept and awaited together; see L<PAGI::Response::Writer/DESCRIPTION>.

=head1 SEE ALSO

L<PAGI::Response::Writer>, L<PAGI::Response::Stream::Producer>, L<PAGI::Response>

=cut

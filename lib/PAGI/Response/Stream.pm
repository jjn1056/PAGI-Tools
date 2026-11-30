package PAGI::Response::Stream;

use v5.24;
use warnings;
use parent 'PAGI::Response';
use Carp ();
use Future;
use Future::AsyncAwait;
use Scalar::Util ();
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

# The body: a source, an object asked for each chunk with next_chunk (pull),
# or code, an async sub given the writer (push). An object is looked at
# first, so a blessed code reference with a next_chunk is a source. A
# format with another way to give its content makes it into one of these.
sub prepare_body {
    my ($self, $args) = @_;
    my $body = $args->{body};
    return $body if Scalar::Util::blessed($body) && $body->can('next_chunk');
    return $body if ref $body eq 'CODE';
    Carp::croak('body must be a source or code: an object with a next_chunk method, '
        . 'or an async sub given the writer, body => async sub { my ($writer) = @_; ... }');
}

# The base's headers, without the derived length: a stream's isn't known.
# A format on Stream whose bytes are all in hand (prepare_body returned
# them, not a source or code) keeps its length.
sub prepare_headers {
    my ($self, $args, %prepared) = @_;
    return $self->SUPER::prepare_headers($args, %prepared, body => ref $prepared{body} ? undef : $prepared{body});
}

# The class of the writer the body is given. A subclass names its own.
sub writer_class { return 'PAGI::Response::Writer' }

# The bytes write_item writes for an item: here, the item as it is. A
# format overrides this.
sub format_item {
    my ($self, $item) = @_;
    return $item;
}

# What a request streams: the body, as it was built. A format whose body
# has to be made into what a stream takes with something that uses the
# response does that here, for each request, so nothing the response keeps
# holds the response.
sub stream_body { return $_[0]->body }

# Serving the stream: the body runs with a writer until it returns, then
# the end goes, and the trailers it returned if declared. Code is called
# with the writer; a source is piped to it, a chunk at a time. The body runs in
# run_until_end, so a client leaving cancels it and nothing more is sent.
# The news of a leave comes later, from the loop, and a body may return
# normally before it arrives; whether the client has gone is read from
# disconnect_reason, which knows at once.
sub start {
    my ($self, $head, $scope) = @_;
    my $body = $self->stream_body;
    return $self->SUPER::start($head, $scope) unless ref $body;    # bytes in hand: sent whole
    # Streaming is what this request gets, so its trailers are declared now,
    # on its head; a subclass that answers some other way never gets here.
    $head->declare_trailers if $self->has_trailers;
    my $source = Scalar::Util::blessed($body) ? $body : undef;
    return async sub {
        my ($send) = @_;
        my $connection = $scope->{'pagi.connection'};
        my $writer = $self->writer_class->_new(response => $self, head => $head, send => $send, connection => $connection);
        if (defined $connection->disconnect_reason) {    # gone before we began: nothing runs
            return unless $source;
            $writer->_closes($source);              # but a source is still closed
            await $writer->_ended('disconnected');
            return;
        }
        my $ok = eval {
            # The body's own Future goes to run_until_end, so a cancel of it is
            # reported; its trailers are what the body returned. A call that
            # resolves with the client still there means the body finished.
            my $body_work;
            await $connection->run_until_end(sub {
                $body_work = Future->call(sub { $source ? $writer->pipe_from($source) : $body->($writer) });
            });
            await $writer->_end($body_work->get) if $connection->is_connected;
            1;
        };
        my $error = $@;
        # The outcome reports the response, not the body: the client can leave
        # while the ending is still being sent.
        await $writer->_ended(!$ok ? 'failed' : defined $connection->disconnect_reason ? 'disconnected' : 'finished');
        die $error unless $ok;
        return;
    };
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response::Stream - a response whose body is written as it's made

=head1 SYNOPSIS

    use v5.40;
    use utf8;   # the characters in this file are characters, not bytes
    use Future::AsyncAwait;
    use Future::IO;
    use PAGI::Response::Stream;

    my $app = async sub ($scope, $receive, $send) {
        die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
        my $response = PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            body         => async sub ($writer) {
                for my $n (1 .. 3) {
                    await $writer->write_text("Line $n of 3 ✔\n");   # characters, as UTF-8
                    await Future::IO->sleep(1);
                }
            },    # returning ends the stream
        );
        await $response->call($scope, $receive, $send);
    };

    $app;

=head1 DESCRIPTION

A L<PAGI::Response> whose body is sent a chunk at a time, as it's made:
for a response whose length isn't known before it starts, or that never
ends by itself (a feed). Like Starlette's C<StreamingResponse>.

The body comes one of two ways (L</PULL OR PUSH>): a B<source>, an object
the stream asks for each next chunk, or B<code>, an async sub given a
L<PAGI::Response::Writer> that writes the chunks itself.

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

=head1 CONSTRUCTOR ARGUMENTS

As L<PAGI::Response>'s, with these differences.

=over 4

=item body

Required, in one of two forms (L</PULL OR PUSH>):

A source: an object with a C<next_chunk> method. The stream calls it for
each next chunk of bytes, writes the chunk, and waits for the write before
it asks again; C<undef> ends the stream. C<next_chunk> may return the
chunk or a Future of it. An object is looked at first, so a blessed code
reference with a C<next_chunk> is a source.

Or code: an async sub, given the writer. What it returns is ignored, unless
C<has_trailers> is declared: then it's the trailers.

Anything else dies at C<new>.

=item has_trailers

True if trailers follow the body. The start has to say so, so you declare
it here; the body returns them, as a list of name and value pairs.
Trailers need the code form: a source has no way to return them, so a
stream with a source and C<has_trailers> sends an empty list.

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
            return [
                ['content-digest', 'sha-256=:' . $sha->b64digest . '=:'],
                ['x-body-length',  $length],
            ];
        },
    );

To end early, return early, with the trailers you want sent then. A body
that returns none sends an empty list. On a 204 or 304 the server drops
them, as it drops the body.

=item headers

As L<PAGI::Response>'s, except that no Content-Length is worked out: a
stream's length isn't known. One you give is sent as given.

=back

=head1 METHODS

=head2 start

    my $sender = $response->start($head, $scope);

L<PAGI::Response/start>, for a stream; C<call> is L<PAGI::Response>'s. What
it returns runs the body with a new writer, then sends the end. The start
goes with the first write, or with the end. A client that left
before C<call> began: the body never runs and nothing is sent. A body that
dies: C<call> dies with its error, unchanged, and no end goes. Either way,
C<on_close> callbacks run before C<call> returns or dies. If you cancel
C<call>'s Future, nothing after that point runs, C<on_close> included; see
L</TIMING OUT A STREAM>.

=head2 writer_class

    sub writer_class { 'My::Writer' }   # a subclass of PAGI::Response::Writer

The class of the writer the body is given: L<PAGI::Response::Writer> here.
A subclass of Stream names a subclass of the writer to change how writing
works; see L</SUBCLASSING>.

=head2 format_item

    sub format_item ($self, $item) { ...; return $bytes }

The bytes L<PAGI::Response::Writer/write_item> writes for an item: here,
the item as it is. A format overrides it; see L</SUBCLASSING>.

=head2 stream_body

    my $body = $response->stream_body;

What a request streams: here, C<body>, as it was built. C<start> asks for
it once for each request. A format with an argument of its own for its
content overrides it to make what it kept as the body into what a stream
takes; see L</SUBCLASSING>.

=head2 prepare_body

C<body>, checked to be a source or code.

=head2 prepare_has_trailers

    my $declared = $response->prepare_has_trailers($args);

Whether trailers follow: C<has_trailers>, as true or false. It's worked out
before the headers, and a subclass extends it the way it extends any other
C<prepare_*> step (L<PAGI::Response/prepare>).

=head2 prepare_headers

L<PAGI::Response>'s, without the derived Content-Length, unless
C<prepare_body> returned bytes in hand.

=head1 PULL OR PUSH

A source is the first choice for anything that isn't trivial. It is an
object that produces chunks: it has its own arguments and its own state, it
can be tested without a response, and a framework can hand one over as the
body with no Stream subclass. The stream does the writing, at the pace the
client reads:

    package ReportRows {
        use v5.40;
        use Future::AsyncAwait;
        sub new ($class, %args) { bless {%args}, $class }
        async sub next_chunk ($self) {
            my $row = await $self->{cursor}->next_row // return undef;    # undef: no more
            return Encode::encode('UTF-8', join(',', @$row) . "\r\n");   # bytes
        }
    }

    PAGI::Response::Stream->new(
        content_type => 'text/csv; charset=utf-8',
        filename     => 'report.csv',
        body         => ReportRows->new(cursor => $cursor),
    );

C<next_chunk> returns bytes, or a Future of them (an C<async sub> does);
C<undef>, or a Future of it, is the end. Empty chunks are skipped. It is
the same contract as L<PAGI::Response::Writer/pipe_from>, which is what the
stream uses. A source that dies before its first chunk has sent nothing,
so the error can still be answered with another response.

A source may have a C<close> method. It is called exactly once when the
stream ends, for any reason, and told how it ended:
C<< $source->close($outcome) >>, with C<finished> (the source gave its last
chunk and the end was sent), C<disconnected> (the client left, or had gone
before the stream began and the source was never asked) or C<failed>
(something died). That is where a cursor is finished or a handle closed,
and a source may ignore the outcome:

        sub close ($self, $outcome) {
            $outcome eq 'finished' ? $self->{cursor}->commit : $self->{cursor}->rollback;
        }

It may return a Future, which is waited for; a C<close> that dies is warned
about, as an C<on_close> callback is. WSGI (PEP 3333), Rack and PSGI call
an optional C<close> on a response body in the same way, and pass it
nothing; we pass the outcome, so a source can roll back on a failure.

Code is for control over the writing: text and bytes mixed, items of a
format (C<write_item>), several sources one after another, a decision
between writes, trailers, or cleanup of your own with C<on_close>:

    PAGI::Response::Stream->new(body => async sub ($writer) {
        await $writer->write_text("# report\n");
        await $writer->pipe_from($rows);
    });

Either way the body runs the same: it is cancelled when the client leaves,
and the end is sent when it finishes.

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

=back

Text from the request, a query string say, arrives as bytes: decode it
before you treat it as characters. F<examples/response/stream.pl> takes a
message from the query string through to C<write_text>.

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

For that the body asks the server how much it's holding, through the
scope's C<pagi.transport>, which the body closes over: the writer doesn't
carry it.

    my $transport = $scope->{'pagi.transport'};    # absent on some servers
    my $response = PAGI::Response::Stream->new(
        content_type => 'text/plain; charset=utf-8',
        body         => async sub ($writer) {
            while (defined(my $reading = await $sensor->next)) {
                # Skip a reading while the client is behind.
                next if $transport && $transport->buffered_amount > 32_768;
                await $writer->write_text("$reading\n");
            }
        },
    );

Use C<buffered_amount>, which every server that offers C<pagi.transport>
must have, rather than its C<on_drain> and C<on_high_water> callbacks,
which a server may fire differently or not at all (L<PAGI::Spec::Www>,
C<pagi.transport>).

=head1 SUBCLASSING

A format whose body is a run of items overrides C<format_item>, and the body
writes items. L<PAGI::Response::NDJSON> is one, shipped; here is another, rows
of CSV:

    package CSV::Rows {
        use v5.40;
        use parent 'PAGI::Response::Stream';
        use Encode ();

        sub default_content_type { 'text/csv; charset=utf-8' }

        sub format_item ($self, $row) {
            return Encode::encode('UTF-8', join(',', @$row) . "\r\n");
        }
    }

    my $response = CSV::Rows->new(body => async sub ($writer) {
        for my $id (1 .. 3) { await $writer->write_item([$id, "row $id"]) }
    });

Stream knows one kind of source, an object with C<next_chunk>, and a
format doesn't teach it another. A format with an argument of its own for
its content makes that argument into what a stream takes, and everything
after is Stream's. For a source of items there is
L<PAGI::Response::Stream::Items>, which makes one into a source of chunks,
given the code that formats an item.

The way to do it: keep the item source as the body (C<prepare_body>), note
that it came by your argument (C<prepare>), and wrap it for each request in
C<stream_body>, formatting through the response's own C<format_item>. With
this added to the class above, C<rows> may be an object with C<next_item>:

        use Carp ();
        use Scalar::Util ();
        use PAGI::Response::Stream::Items;

        sub prepare ($self, $args) {
            $self->{from_rows} = exists $args->{rows} ? 1 : 0;
            return $self->SUPER::prepare($args);
        }

        sub prepare_body ($self, $args) {
            return $self->SUPER::prepare_body($args) unless exists $args->{rows};
            Carp::croak('rows must be a source: an object with a next_item method')
                unless Scalar::Util::blessed($args->{rows}) && $args->{rows}->can('next_item');
            return $args->{rows};
        }

        sub stream_body ($self) {
            my $body = $self->SUPER::stream_body;
            return $body unless $self->{from_rows};
            return PAGI::Response::Stream::Items->new(source => $body, format => sub ($row) { $self->format_item($row) });
        }

    my $response = CSV::Rows->new(rows => Orders->new(cursor => $cursor), filename => 'orders.csv');

Each row the source gives is formatted and sent; its optional C<close> is
called once when the stream ends, with the outcome, as any source's is
(L</PULL OR PUSH>). Since the rows go through C<format_item>, a subclass
that overrides it changes what C<< rows => $source >> sends and what
C<write_item> in a C<body> sends, alike. L<PAGI::Response::NDJSON> is built
this way for C<items>.

C<stream_body> goes by which argument the source came as, not by what
methods it has: an object with both C<next_item> and C<next_chunk>, given
as C<body>, is a source of chunks. C<body> is still Stream's, code or a
source of chunks: a subclass adds to what its parent takes, and refuses
none of it. This class doesn't check that only one of C<rows> and C<body>
was given: C<rows> is used. L<PAGI::Response::NDJSON> does check, for
C<items>.

Don't convert in C<prepare> with a closure over the response: the response
holds its body, so that is a cycle. Convert in C<stream_body>, where the
adapter lasts only as long as the request.

A format whose content can also be all in hand returns it, as bytes, from
C<prepare_body>: such a response isn't streamed, but sent whole, with its
Content-Length, as a L<PAGI::Response> sends its body.
L<PAGI::Response::NDJSON> does this for an array of items.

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

L<PAGI::Response::Writer>, L<PAGI::Response::Stream::Items>, L<PAGI::Response>

=cut

package PAGI::SSE;
use v5.24;
use warnings;
use parent 'PAGI::HTTPConnection';
use Carp ();
use Class::Tiny { keepalive_interval => 0 };
use Future;
use Future::AsyncAwait;
use JSON::MaybeXS ();
use PAGI::Headers ();
use PAGI::Utils ();

sub prepare {
    my ($self, $args) = @_;
    my $type = $self->scope->{type} // '';
    Carp::croak "PAGI::SSE requires scope type 'sse', got '$type'"
        unless $type eq 'sse';
    $self->{receive} = $args->{receive};
    $self->{send} = $args->{send};
    $self->SUPER::prepare($args);
    return;
}

sub method        { $_[0]->scope->{method} }
sub last_event_id { $_[0]->headers->get_single('last-event-id') }

sub connection_state {
    my ($self) = @_;
    return 'closed' if $self->is_closed;
    return 'closing' if $self->{close_send};
    return $self->{started} ? 'started' : 'pending';
}

sub is_started    { $_[0]->connection_state eq 'started' }
sub is_connected  { $_[0]->is_started }
sub _was_accepted { $_[0]{started} }

async sub start {
    my ($self, %opts) = @_;
    Carp::croak 'SSE start requires an unanswered request'
        if $self->connection->response_started;

    my $event = {type => 'sse.start', status => $opts{status} // 200};
    $event->{headers} = PAGI::Headers->as_pairs($opts{headers}) if exists $opts{headers};
    await $self->{send}->($event);

    $self->{started} = 1;
    my $interval = $self->keepalive_interval;
    await $self->keepalive($interval) if $interval > 0 && $self->is_started;
    return $self;
}

async sub decline {
    my ($self, $response) = @_;
    Carp::croak 'Cannot decline after a response started' if $self->connection->response_started;
    my $app = $response->to_app;
    await $app->($self->scope, $self->{receive}, $self->{send});
    return $self;
}

async sub close {
    my ($self, %opts) = @_;
    unless ($self->{close_send}) {
        return $self if $self->is_closed;
        Carp::croak 'SSE close requires a started stream; use decline before start' unless $self->{started};
        my $event = {type => 'sse.close'};
        $event->{reason} = $opts{reason} if defined $opts{reason};
        $self->{close_send} = Future->call($self->{send}, $event);
    }
    await $self->{close_send}->without_cancel;
    return $self;
}

sub json_codec {
    my ($self) = @_;
    return $self->{json_codec} //= JSON::MaybeXS->new(utf8 => 0, allow_nonref => 1);
}

async sub _emit {
    my ($self, $event) = @_;
    Carp::croak 'SSE requires a completed start' unless $self->{started};
    Carp::croak 'Cannot send on closed SSE stream'
        if $self->{close_send} || $self->connection->response_complete;
    await $self->{send}->($event);
    return $self;
}

async sub send_text {
    my ($self, $text, %fields) = @_;
    $text = "$text" if defined $text;
    return await $self->send_event(%fields, data => $text);
}

async sub send_json {
    my ($self, $value, %fields) = @_;
    my $data = $self->json_codec->encode($value);
    return await $self->send_event(%fields, data => $data);
}

async sub send_event {
    my ($self, %fields) = @_;
    my $event = {type => 'sse.send', data => $fields{data}};
    for my $field (qw(event id)) {
        $event->{$field} = "$fields{$field}" if defined $fields{$field};
    }
    $event->{retry} = $fields{retry} if defined $fields{retry};
    return await $self->_emit($event);
}

async sub pipe_from {
    my ($self, $feed, %opts) = @_;
    my $send = $opts{via} // sub { $self->send_event(data => $_[0]) };
    while ($self->is_started) {
        my $item = await $feed->next_item;
        last unless $self->is_started && defined $item;
        await $send->($item);
    }
    return;
}

async sub send_comment {
    my ($self, $text) = @_;
    return await $self->_emit({type => 'sse.comment', comment => PAGI::Utils::_string_value($text)});
}

sub keepalive {
    my ($self, $interval, $comment) = @_;
    return $self->_emit({type => 'sse.keepalive', interval => $interval // 0, comment => $comment // ''});
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::SSE - Answer a PAGI server-sent events request and send events

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response;
    use PAGI::SSE;

    my @steps = qw(queued running complete);
    my %resume_at = ('' => 0, '1' => 1, '2' => 2, '3' => 3);

    async sub ($scope, $receive, $send) {
        my $sse = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
        my $from = $resume_at{$sse->last_event_id // ''} // 0;
        return await $sse->decline(PAGI::Response->new(status => 204))
            if $from == @steps;

        await $sse->start;
        for my $i ($from .. $#steps) {
            await $sse->send_text($steps[$i], event => 'progress', id => $i + 1);
        }
        await $sse->close;
        return;
    };

=head1 DESCRIPTION

This helper requires a server implementing PAGI WWW 0.8.
One SSE helper serves one C<sse> request. Inspect the request, then choose
an HTTP response with C<decline> or an event stream with C<start>. Await
C<start> before handing the helper to producers. Each send returns a Future
so a producer can wait for the server before fetching its next item.

The helper inherits URI, cookies, headers, query parameters, application
state and route parameters from L<PAGI::HTTPConnection>. A framework can
subclass C<PAGI::SSE> and call C<SUPER::prepare($args)> before adding its
own fields. Pass the constructed object to code sharing this stream.

To wrap a channel, read or replace C<< $args->{send} >> or
C<< $args->{receive} >> B<before> calling C<SUPER::prepare($args)>.
This release first stores those private callbacks in C<prepare>.
Subclasses that previously read the object's private fields on entry
should now use the arguments.

=head1 REQUEST AND HANDSHAKE

=head2 new, method, last_event_id

Supply C<scope>, C<receive> and C<send> by name. C<method> returns the HTTP
method, including C<POST>. C<last_event_id> returns the single Last-Event-ID
header value, preserving an empty string and C<0>. An absent or repeated
header returns C<undef>. The application chooses IDs and replay policy.

In the synopsis every worker knows that event 2 means C<running>.
For a live job, a reconnect may reach a different worker or host.
Assign each update an ID once and keep the job's history where any
worker can read the events after that ID.

=head2 start, decline

C<< await $sse->start >> starts a 200 response. Optional C<status> and
C<headers> pass response metadata. Headers may be pairs, a flat arrayref
or a header object. See L<PAGI::Headers/as_pairs>. The server supplies
default event-stream headers. One handler owns the handshake. Choose
C<start> or C<decline> and await it before handing the stream to another
task. Do not race the two answers or cancel a handshake in progress.

C<< await $sse->decline($response) >> delegates to a response or an
application object with C<to_app> using the original scope and channels.
If the start send fails, the handler can still decline an unanswered
request. A peer may leave while authorization is pending. The refusal
app can still run and its first interrupted send will fail.
The 204 in the synopsis tells a returning browser to stop reconnecting.

=head1 SENDING EVENTS

=head2 send_text, send_json

    await $sse->send_text('ready');
    await $sse->send_json({ percent => 50 }, event => 'progress', id => '42');

C<send_text> takes Perl characters. Empty strings and multiple lines
are fine. It stringifies objects in the usual Perl way. Passing a plain
reference can expose its address. Use C<send_json> for structured data.

The choice matters even for a string. C<send_text('ready')> gives the
browser C<ready>. C<send_json('ready')> gives it C<"ready">, including the
quotes. C<send_json(undef)> sends C<null>.

Both methods accept optional C<event>, C<id> and C<retry> fields after
the payload. An empty C<id> clears the browser's last event ID. C<retry>
sets the reconnection delay in milliseconds and must be a non-negative
integer. Omit a field or pass C<undef> to leave it out.

=head2 send_event

    my $saved = { event => 'progress', id => '42', data => '{"percent":50}' };
    await $sse->send_event(%$saved);

Use C<send_event> to replay an event you already have in this form.
C<data> is required and must contain characters. The other fields are
optional. The server frames the event and encodes it as UTF-8.

C<send_text> and C<send_json> each prepare C<data> and call C<send_event>
once. All three return a Future that resolves to the stream on success.
See L</Set a default event name> to customize every data event.

=head2 json_codec

Override C<json_codec> to supply a codec whose C<encode> returns characters.
The default is a lazy per-stream L<JSON::MaybeXS> codec with C<utf8> off
and C<allow_nonref> on.

=head2 pipe_from

    await $sse->pipe_from($subscription);

After C<start>, borrow a feed whose C<next_item> returns a Future for
one item or C<undef> at EOF. By default each item must be prepared text.
The pipe calls C<< send_event(data => $item) >> once for each item,
including C<"0">, an empty string or a message with several lines.

    await $sse->pipe_from($orders, via => sub ($order) {
        return $sse->send_json($order, event => 'order', id => $order->{sequence});
    });

With C<via>, the callback takes over the send. It receives one item and
must return a Future. Use C<send_text> for an object that stringifies to
text, C<send_json> for a record or C<< send_event(%$item) >> to replay
a prepared event. For several operations, use an C<async sub> and await
each one. Byte chunks that may split a character or record belong to
L<PAGI::Response::Writer/pipe_from>.

The pipe waits for each send or callback before reading again. If the
client leaves, a pending read can finish but its result is discarded.
A callback in progress still runs to completion. Read and callback
failures reach the caller.

EOF leaves the stream open. The caller owns the source and its cleanup.
Give an idle reader a wakeup or deadline. See L</Follow a live feed>
and L</Send records from a cursor>.

=head2 send_comment, keepalive

C<send_comment($text)> sends a comment. C<keepalive($seconds, $comment)>
asks the server to send periodic comments while the stream is open. The
comment defaults to an empty string. Use zero seconds to disable the timer.
Browsers consume comments without dispatching a message to the page.

Pass C<< keepalive_interval => 20 >> to C<new> to enable periodic comments
as part of C<start>. The default is zero. A declined request sends no
keepalive. The session begins when the start send succeeds. If the
initial keepalive then fails, C<start> propagates that failure and
L<PAGI::App::Endpoint::SSE> still awaits session cleanup.

=head2 Send failures

Await each send. An interrupted start, keepalive or data send fails with
category C<pagi.disconnected> and the scope's C<disconnect_reason> as its
first detail. A successful send cannot establish that the subscriber got
the bytes. Sending data before starting or after a local or clean close
is a sequencing error.
For a publisher with several subscribers, see
L</Broadcast one job's progress to several tabs>.

=head1 CONNECTION LIFETIME

C<connection_state> progresses from C<pending> to C<started>, C<closing>
and C<closed>. C<is_started> and C<is_connected> are true while the helper
can issue stream events. C<is_closed>, C<disconnect_reason> and
C<disconnect_detail> read terminal facts from the connection. The helper
uses C<connection> to learn when the peer leaves, leaving C<$receive>
available for the request body. Await each send to let the server pace
the stream. For the optional C<< $sse->transport >> handle, see
L<PAGI::WebSocket/Watching the transport>. The same examples work
with C<< $sse->send_json >>.

C<< await $sse->close >> waits for the terminal send. Concurrent closes
join that send. Cancelling one waiter leaves the shared send running.
Calling C<close> on an ended scope requires no further send.
An optional C<< reason => 'job_complete' >> supplies
server-side diagnostics. If the close send fails, let the failure reach the
server so it can end the scope. Closing the current stream allows the browser to
reconnect. To convey a final message to the page, send it before closing.

For a synchronous callback at scope end, register
C<< $sse->connection->on_end(sub ($reason, $detail) { ... }) >>. The callback's
return value is ignored.

A passive subscriber can await C<< $sse->connection->end_future >> after
a successful start, then await its unsubscribe. An unanswered or declined
request can return directly.

=head1 COOKBOOK

=head2 Set a default event name

Override C<send_event> once to give unnamed data events a name. This
covers text, JSON, replay and feeds from C<pipe_from>. Comments and
heartbeats travel separately.

    use v5.40;

    package MyApp::SSE {
        use parent 'PAGI::SSE';

        sub send_event ($self, %fields) {
            $fields{event} //= 'update';
            return $self->SUPER::send_event(%fields);
        }
    }

Return the parent's Future so the caller waits for the send and sees any
failure. Calling C<send_text> or C<send_json> here would call the override
again.

=head2 Follow a live feed

Compare C</piped>, C</manual> and C</json> in F<examples/sse/feed.pl>.
The first uses C<via> to send reports as JSON and status messages as
text. The second uses a manual loop and sets the event ID from the feed
sequence. The third uses C<send_json> even for scalars, so the
string C<ready> appears on the wire as C<data: "ready">. For cleanup in
an endpoint, see C</feed> in F<examples/endpoint/sse.pl>.

In this example the private subscription supplies text through
C<next_item>. Acquire it after starting the stream. Its synchronous
C<stop> wakes a pending read with C<undef>. C<pipe_from> never stops
a borrowed feed. The application awaits unsubscribe after a disconnect,
a send failure, or the final item.

    use PAGI::Utils qw(with_cleanup);

    await $sse->start;
    return unless $sse->is_started;
    my $conn = $sse->connection;
    my $sub = $feed->subscribe;
    my $registration = $conn->on_end(sub { $sub->stop });
    await with_cleanup($conn, async sub {
        await $sse->pipe_from($sub);
        await $sse->send_text('complete', event => 'done') if $sse->is_started;
        await $sse->close if $sse->is_started;
    }, async sub {
        $registration->remove;
        await $sub->unsubscribe;
    });

L<PAGI::Utils/with_cleanup> waits for the current send before it calls
the second callback. If the client leaves and unsubscribe fails, the
caller sees the unsubscribe error.

=head2 Send records from a cursor

For updates to report 7, the report ID can stay the same for thousands
of events. A browser resuming after update 4200 needs that sequence
number as its last event ID. Keep the report ID in the JSON data.

Here C<updates> returns a Future for a cursor with C<next_item> and
C<close($outcome)>. The handler owns the cursor. C<with_cleanup> waits
for it to close once, including on disconnect or failure.

    use PAGI::Utils qw(with_cleanup);

    await $sse->start;
    return unless $sse->is_started;
    my $cursor = await $reports->updates(7);
    await with_cleanup($sse->connection, async sub {
        await $sse->pipe_from($cursor, via => sub ($row) {
            return $sse->send_json($row, event => 'progress', id => $row->{sequence});
        });
        await $sse->close if $sse->is_started;
    }, sub ($outcome) {
        return $cursor->close($outcome);
    });

Await sends, required writes and cleanup directly.
Give each required operation a timeout. Cancelling a Future alone cannot
tell you whether a database write committed.

=head2 Send one update from a push feed

A push feed may ignore the return value of its callback. To deliver its
next text update, let the callback resolve a Future. The request handler owns
the send and unsubscribe. C<subscribe> here returns an async unsubscribe
callback.

    use Future::Ready qw(select_ready);
    use PAGI::Utils qw(with_cleanup);

    await $sse->start;
    return unless $sse->is_started;
    my $next = Future->new;
    my $unsubscribe = $feed->subscribe(sub ($item) {
        $next->done($item) unless $next->is_ready;
        return;
    });
    await with_cleanup($sse->connection, async sub {
        await select_ready($next, owned => [$sse->connection->end_future]);
        if ($sse->is_started) {
            my $item = $next->get;
            await $sse->send_text($item, event => 'update') if defined $item;
        }
        await $sse->close if $sse->is_started;
    }, sub { $unsubscribe->() });

=head2 Set a deadline for a feed

Send a tick every five seconds for up to a minute. A client that leaves
between ticks wakes the same wait as the deadline.

    use PAGI::Utils qw(abort_after elapsed);
    use Future::IO;

    await $sse->start;
    my $conn = $sse->connection;
    await abort_after($conn, 60, async sub {
        my $end = $conn->end_future;
        my $tick = 0;
        while (await elapsed(sub { Future::IO->sleep(5) }, until => $end)) {
            last unless $sse->is_started;
            await $sse->send_text(++$tick, event => 'tick');
        }
    });

L<PAGI::Utils/elapsed> handles each pause. L<PAGI::Utils/abort_after>
sets one deadline for the entire loop. It aborts the connection even
during a send. The handler still awaits the send and any middleware
running inside it. For a normal end after a fixed number of events,
finish the loop and call C<< $sse->close >> instead.

=head2 Stop watching a shared report

In F<examples/report-room/app.pl> two viewers watch the same SQLite
transaction. The worker keeps the job and handles its failure even if
both leave. Each viewer can set its own deadline.

    use Future::Ready qw(select_ready);
    use Future::IO;

    my $work = $job->{work};
    my @ready = await select_ready($work,
        owned   => [$sse->connection->end_future],
        timeout => Future::IO->sleep(2),
    );
    return unless $sse->is_started;
    if (!@ready) {
        await $sse->send_text('Stopped waiting.', event => 'withdrawn');
    } elsif ($work->is_failed) {
        await $sse->send_text($job->{state}{status}, event => 'failed');
    } else {
        await $sse->send_json([$work->get], event => 'result');
    }
    await $sse->close if $sse->is_started;

L<Future::Ready> borrows the job and retires the viewer's private
observer and timer. An empty C<@ready> means the deadline expired.
A successful query with no matches sends an empty array.

=head2 Broadcast one job's progress to several tabs

For a job running in the same worker as its watchers, keep the active
streams in a hash shared by the publisher and the request handler. Route
the job's SSE requests to C<$watch_job>. Each tab gets its own entry, and
closing that tab removes just its stream.

    use v5.24;
    use Future;
    use Future::AsyncAwait;
    use Scalar::Util qw(refaddr);
    use PAGI::SSE;

    my %watching;
    my $watch_job = async sub {
        my ($scope, $receive, $send) = @_;
        my $sse = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
        await $sse->start;
        return unless $sse->is_started;
        my $key = refaddr($sse);
        $watching{$key} = $sse;
        $sse->connection->on_end(sub { delete $watching{$key}; return });
        await $sse->connection->end_future;
    };

    async sub publish_progress {
        my ($id, $status) = @_;
        my @sends = map {
            $_->send_text($status, event => 'progress', id => $id)
        } values %watching;
        await Future->wait_all(@sends);
        for my $send (@sends) {
            warn "Progress update failed: " . $send->failure if $send->is_failed;
        }
    }

C<wait_all> lets every send finish. Here one failed tab gets a warning
and the others still receive their updates.

When the job records an update, use C<< await publish_progress('42.1', 'running') >>.
The job assigns the ID once so every tab receives the same ID for that
update. A tab that joins later receives future updates. For replay, see
F<examples/sse/job-progress.pl>.

Each worker has its own C<%watching>, even on the same machine.
For watchers on several workers or hosts, publish the update and its
ID to a shared topic. Each worker with watchers subscribes to that topic
and calls C<< await publish_progress($id, $status) >> for its local tabs.
Keep the stream objects and their C<refaddr> keys in that worker.

=head2 Read a POST before choosing a response

Read request bytes from the C<$receive> passed to the handler. An empty
chunk can precede more data. Only a final C<sse.request> with C<more>
false or absent establishes complete input. Keep the bytes it carries.
An interrupted read fails. An early clean response also leaves the input
incomplete if the reader has yet to see that final event.

    my $topic = '';
    while (1) {
        my $event = await $receive->();
        die "Incomplete SSE body\n" unless $event->{type} eq 'sse.request';
        $topic .= $event->{body} // '';
        last unless $event->{more};
    }

F<examples/sse/post-topic.pl> uses that topic to start a stream or decline
with an HTTP response. F<examples/sse/job-progress.pl> is the runnable
replay example from the synopsis.

=cut

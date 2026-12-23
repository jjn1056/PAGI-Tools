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

async sub send {
    my ($self, $text) = @_;
    return await $self->_emit({type => 'sse.send', data => PAGI::Utils::_string_value($text)});
}

async sub send_json {
    my ($self, $value) = @_;
    return await $self->send($self->json_codec->encode($value));
}

async sub send_event {
    my ($self, %opts) = @_;
    my $data = $opts{data};
    $data = PAGI::Utils::_string_value($data) // $self->json_codec->encode($data) if ref $data;
    my $event = {type => 'sse.send', data => $data};
    for my $field (qw(event id)) {
        $event->{$field} = PAGI::Utils::_string_value($opts{$field}) // $opts{$field}
            if defined $opts{$field};
    }
    $event->{retry} = $opts{retry} if defined $opts{retry};
    return await $self->_emit($event);
}

async sub pipe_from {
    my ($self, $feed) = @_;
    while ($self->is_started) {
        my $item = await $feed->next_item;
        last unless $self->is_started && defined $item;
        await $self->send_event(data => $item);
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
            await $sse->send_event(event => 'progress', id => $i + 1, data => $steps[$i]);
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

=head2 send, send_event, send_json, json_codec

C<< await $sse->send($text) >> sends one data event. Text takes Perl
characters, including empty strings and multiple lines. The server frames
the event and encodes it for the wire.

C<< send_event(data => $data, event => $name, id => $id, retry => $ms) >>
requires data. The other fields are optional. Retry is a non-negative
integer in milliseconds. A stringifiable object supplies text. Other data
references are encoded as JSON. A server rejection fails the send Future.

C<send_json($value)> sends JSON data, including scalar values and null.
Override C<json_codec> to supply a codec whose C<encode> returns characters.
Both JSON send paths use it. The default is a lazy per-stream L<JSON::MaybeXS>
codec with C<utf8> off and C<allow_nonref> on.

=head2 pipe_from

    await $sse->pipe_from($subscription);

After C<start>, borrow a feed whose C<next_item> returns a Future for
one complete item or C<undef> at EOF. Each defined item goes to C<send_event> as
C<data>. Text stays text, including C<"0">, an empty string and multiple
lines. A hashref becomes JSON data. Its keys never become SSE fields.
Use C<send_json> explicitly for JSON scalars. Byte chunks, which may
split characters or records, belong to L<PAGI::Response::Writer/pipe_from>.

Wait for each send before pulling again. After disconnect a pending read
can finish. Its result is discarded. A source that can wait forever
needs a wakeup or a deadline. A send in progress can still fail. Read and send
failures reach the caller. C<undef> means EOF and leaves a live stream
open. The caller owns the ending and unsubscribe. Use an explicit loop
for metadata, acknowledgement, shared reads or work that must finish.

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

=head2 Follow a live feed

Compare C</piped>, C</manual> and C</json> in F<examples/sse/feed.pl>.
The first sends the report as data. The second uses the feed sequence
as the event ID. The third uses C<send_json> even for scalars, so the
string C<ready> appears on the wire as C<data: "ready">. For cleanup in
an endpoint, see C</feed> in F<examples/endpoint/sse.pl>.

The private subscription provides an awaitable C<next_item> and
C<unsubscribe>. Acquire it after starting the stream. Its synchronous
C<stop> wakes a pending read with C<undef>. C<pipe_from> never stops
a borrowed feed. The application awaits unsubscribe after a disconnect,
a send failure, or the final item.

    await $sse->start;
    return unless $sse->is_started;
    my $sub = $feed->subscribe;
    my $registration = $sse->connection->on_end(sub { $sub->stop });
    my $ok = eval {
        await $sse->pipe_from($sub);
        await $sse->send_event(event => 'done', data => 'complete') if $sse->is_started;
        await $sse->close if $sse->is_started;
        1;
    };
    my $error = $@;
    $registration->remove;
    my $released = eval { await $sub->unsubscribe; 1 };
    my $cleanup_error = $@;
    if (!$ok) {
        warn $cleanup_error unless $released;
        die $error;
    }
    die $cleanup_error unless $released;

For updates to report 7, the report ID can stay the same for thousands
of events. A browser resuming after update 4200 needs that sequence
number as its last event ID. To set metadata, replace the pipe above
with an explicit loop. Keep the report ID in the data.

    while ($sse->is_started) {
        my $item = await $sub->next_item;
        last unless $sse->is_started && defined $item;
        await $sse->send_event(event => 'progress', id => $item->{sequence}, data => $item);
    }

Await sends, required writes and cleanup directly.
Give each required operation a timeout. Cancelling a Future alone cannot
tell you whether a database write committed.

A push feed may ignore the return value of its callback. To deliver its
next update, let the callback resolve a Future. The request handler owns
the send and unsubscribe. C<subscribe> here returns an async unsubscribe
callback.

    use Future::Ready qw(select_ready);

    await $sse->start;
    return unless $sse->is_started;
    my $next = Future->new;
    my $unsubscribe = $feed->subscribe(sub ($item) {
        $next->done($item) unless $next->is_ready;
        return;
    });
    my $ok = eval {
        await select_ready($next, owned => [$sse->connection->end_future]);
        if ($sse->is_started) {
            my $item = $next->get;
            await $sse->send_event(event => 'update', data => $item) if defined $item;
        }
        await $sse->close if $sse->is_started;
        1;
    };
    my $error = $@;
    my $released = eval { await $unsubscribe->(); 1 };
    my $cleanup_error = $@;
    if (!$ok) {
        warn $cleanup_error unless $released;
        die $error;
    }
    die $cleanup_error unless $released;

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
            await $sse->send_event(event => 'tick', data => ++$tick);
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
        await $sse->send_event(event => 'withdrawn', data => 'Stopped waiting.');
    } elsif ($work->is_failed) {
        await $sse->send_event(event => 'failed', data => $job->{state}{status});
    } else {
        await $sse->send_event(event => 'result', data => [$work->get]);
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
            $_->send_event(event => 'progress', id => $id, data => $status)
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

Each worker has its own C<%watching>, even when the workers run on the same
machine. For a job with watchers on several workers or hosts, publish the
update and its ID through a shared backend such as Redis with
C<PAGI::Middleware::Channels>. Each subscribed worker awaits
C<publish_progress> to deliver that update to its local tabs.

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

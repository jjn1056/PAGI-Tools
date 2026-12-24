package PAGI::WebSocket;
use v5.24;
use warnings;
use parent 'PAGI::HTTPConnection';
use Carp ();
use Future;
use Future::AsyncAwait;
use JSON::MaybeXS ();
use PAGI::Headers ();

sub prepare {
    my ($self, $args) = @_;
    my $type = $self->scope->{type} // '';
    Carp::croak "PAGI::WebSocket requires scope type 'websocket', got '$type'"
        unless $type eq 'websocket';
    $self->{receive} = $args->{receive};
    $self->{send} = $args->{send};
    $self->SUPER::prepare($args);
    return;
}

sub subprotocols { $_[0]->scope->{subprotocols} // [] }
sub close_code   { $_[0]->connection->close_code }
sub close_reason { $_[0]->connection->close_reason }

sub connection_state {
    my ($self) = @_;
    return 'closed' if $self->is_closed;
    return 'closing' if $self->{close_send};
    return $self->{accepted} ? 'connected' : 'connecting';
}

sub is_connected  { $_[0]->connection_state eq 'connected' }
sub _was_accepted { $_[0]{accepted} }

async sub accept {
    my ($self, %opts) = @_;
    Carp::croak 'WebSocket accept requires an unanswered request'
        if $self->connection->response_started;

    my $event = {type => 'websocket.accept'};
    $event->{subprotocol} = $opts{subprotocol} if exists $opts{subprotocol};
    $event->{headers} = PAGI::Headers->as_pairs($opts{headers}) if exists $opts{headers};
    await $self->{send}->($event);

    $self->{accepted} = 1;
    return $self;
}

async sub deny {
    my ($self, $response) = @_;
    Carp::croak 'Cannot deny after a response started' if $self->connection->response_started;
    my $app = $response->to_app;
    await $app->($self->scope, $self->{receive}, $self->{send});
    return $self;
}

async sub close {
    my ($self, $code, $reason) = @_;
    unless ($self->{close_send}) {
        return $self if $self->is_closed;
        Carp::croak 'WebSocket close requires accept; use deny before accept' unless $self->{accepted};
        $self->{close_send} = Future->call($self->{send}, {
            type => 'websocket.close', code => $code // 1000,
            reason => defined $reason ? "$reason" : '',
        });
    }
    await $self->{close_send}->without_cancel;
    return $self;
}

async sub _emit {
    my ($self, $event) = @_;
    Carp::croak 'WebSocket requires a completed accept' unless $self->{accepted};
    Carp::croak 'Cannot send on closed WebSocket'
        if $self->{close_send} || $self->connection->response_complete;
    await $self->{send}->($event);
    return $self;
}

async sub send_text {
    my ($self, $text) = @_;
    $text = "$text" if defined $text;
    return await $self->_emit({type => 'websocket.send', text => $text});
}

async sub send_bytes {
    my ($self, $bytes) = @_;
    $bytes = "$bytes" if defined $bytes;
    utf8::downgrade($bytes, 1) or Carp::croak 'send_bytes requires octets';
    return await $self->_emit({type => 'websocket.send', bytes => $bytes});
}

sub json_codec {
    my ($self) = @_;
    return $self->{json_codec} //= JSON::MaybeXS->new(utf8 => 0, allow_nonref => 1);
}

async sub send_json {
    my ($self, $value) = @_;
    return await $self->send_text($self->json_codec->encode($value));
}

sub keepalive {
    my ($self, $interval, $timeout) = @_;
    my $event = {type => 'websocket.keepalive', interval => $interval // 0};
    $event->{timeout} = $timeout if defined $timeout;
    return $self->_emit($event);
}

async sub receive {
    my ($self) = @_;
    return undef if $self->is_closed;
    Carp::croak 'WebSocket requires a completed accept' unless $self->{accepted};
    while (my $event = await $self->{receive}->()) {
        # The initial connect may still be queued when the app accepts.
        next if $event->{type} eq 'websocket.connect' && $self->is_connected;
        return $event if $event->{type} eq 'websocket.receive';
        return undef;
    }
    return undef;
}

async sub _payload {
    my ($self, $kind) = @_;
    while (my $event = await $self->receive) {
        return $event->{$kind} if defined $event->{$kind};
    }
    return undef;
}

sub receive_text  { $_[0]->_payload('text') }
sub receive_bytes { $_[0]->_payload('bytes') }

async sub receive_json {
    my ($self) = @_;
    my $text = await $self->receive_text;
    return undef unless defined $text;
    return $self->json_codec->decode($text);
}

async sub each_message {
    my ($self, $callback) = @_;
    Carp::croak 'WebSocket requires a completed accept' if $self->connection_state eq 'connecting';
    while ($self->is_connected) {
        my $event = await $self->receive;
        last unless $event && $self->is_connected;
        await Future->wrap(scalar $callback->($event));
    }
    return;
}

sub _each_payload {
    my ($self, $kind, $callback) = @_;
    return $self->each_message(sub {
        my ($event) = @_;
        return unless defined $event->{$kind};
        return $callback->($event->{$kind});
    });
}

sub each_text  { $_[0]->_each_payload(text => $_[1]) }
sub each_bytes { $_[0]->_each_payload(bytes => $_[1]) }

sub each_json {
    my ($self, $callback, %opts) = @_;
    return $self->each_text(sub {
        my ($text) = @_;
        my $codec = $self->json_codec;
        my $data;
        unless (eval { $data = $codec->decode($text); 1 }) {
            my $error = $@;
            return $opts{on_invalid_json}
                ? $opts{on_invalid_json}->($text, $error)
                : $self->handle_invalid_json($text, $error);
        }
        return $callback->($data);
    });
}

# A client's invalid JSON is its error, not the server's: close with 1007.
async sub handle_invalid_json {
    my ($self, $text, $error) = @_;
    await $self->close(1007, 'invalid JSON');
    return;
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::WebSocket - Accept, use and close a PAGI WebSocket connection

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::WebSocket;

    async sub ($scope, $receive, $send) {
        my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
        await $ws->accept;
        await $ws->each_text(async sub ($text) {
            await $ws->send_text($text);
        });
        return;
    };

=head1 DESCRIPTION

Construct one WebSocket for the handler and pass it to code that reads or
writes messages. It inherits the request URI, query parameters, cookies,
headers, application state and route parameters from L<PAGI::HTTPConnection>.
The handler can inspect any of them before answering the handshake.

=head1 HANDSHAKE AND CLOSE

=head2 new

Give C<scope>, C<receive> and C<send> by name. Each call returns a new
object bound to those channels. The scope must have type C<websocket> and
a C<pagi.connection> from a server implementing PAGI WWW 0.8.
One handler owns the handshake. Choose C<accept> or C<deny> and await
it before sharing the socket. Do not race the two answers or cancel a
handshake in progress. Pass the same socket to handlers and broadcasters.
Middleware that needs request metadata can use L<PAGI::HTTPConnection>.

=head2 subprotocols, accept

C<subprotocols> returns the array reference of protocols the client offered.
Await C<< $ws->accept >> before reading messages, starting producers or
enabling keepalive. If acceptance fails, the Future carries the handshake
error. Let it propagate, or send an HTTP refusal if the connection is live
and C<< $ws->connection->response_started >> is false. To select a protocol
use C<< accept(subprotocol => $chosen) >>. Optional C<headers> takes
pairs, a flat arrayref or a header object. See L<PAGI::Headers/as_pairs>.
C<receive> skips a queued C<websocket.connect>.

=head2 deny

Before acceptance, send an HTTP response to the client.

    await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'Members only'));

Supply a response or an application object with C<to_app>. The refusal
runs on the original scope with this helper's callbacks. If the peer
leaves while authorization is pending, an unanswered request can still
reach the refusal app. Its first interrupted send fails.

=head2 close

C<await $ws-E<gt>close(1000, 'done')> waits for the local close send.
The defaults are 1000 and an empty reason. Concurrent closes join one send.
The client may still be completing its half of the handshake.
Cancelling one waiter leaves the shared close send running. Calling
C<close> after the scope has ended requires no second Close.

C<< await $ws->connection->end_future >> returns the disconnect reason,
or C<undef> on clean completion. Read the peer's close code and reason
from the connection. For a callback, use C<< $ws->connection->on_end($callback) >>.
It receives the PAGI disconnect reason and detail. Its return value is ignored.

A refused or unanswered handshake can return directly. On handler failure,
finish any application cleanup and propagate the error so the server can
end the scope.

=head2 connection_state, is_connected, is_closed

C<connection_state> returns C<connecting>, C<connected>, C<closing> or
C<closed>. C<is_connected> means this helper has accepted and can still
send data. During a local close the underlying transport can remain live.
C<state> is the inherited application state object.

=head2 close_code, close_reason, disconnect_reason, disconnect_detail

These read the terminal facts from the server connection. Use
C<close_code> and C<close_reason> for peer Close information, and
C<disconnect_reason> and C<disconnect_detail> to diagnose how the scope
ended. See L<PAGI::Spec::Www/Connection Object Interface>.

=head1 MESSAGES

Use C<receive> or a typed receive method to read one message at a time.
Use C<each_message> or a typed loop to handle messages in order. For a
class with a method per hook, implement C<on_receive> on
L<PAGI::App::Endpoint::WebSocket>.

=head2 send_text, send_bytes, send_json

Await each send. C<send_text> takes characters and C<send_bytes> takes
octets. Both use ordinary Perl stringification, as does the reason you
give to C<close>. For structured data, use C<send_json> to encode the
value as a JSON text message. The server handles UTF-8 on the wire.

=head2 json_codec

Returns the codec used by all JSON sends and receives. Its C<encode>
returns Perl characters for a text message and its C<decode> accepts
characters. Each socket creates its default L<JSON::MaybeXS> codec on
first use, with C<utf8> off and C<allow_nonref> on.

A subclass that needs stable key ordering can configure its own codec:

    package MyApp::WebSocket {
        use v5.40;
        use parent 'PAGI::WebSocket';
        use JSON::MaybeXS ();
        sub json_codec ($self) {
            return $self->{json_codec} //= JSON::MaybeXS->new(
                utf8 => 0, allow_nonref => 1, canonical => 1,
            );
        }
    }

=head2 Send failures

Await each send. An interrupted accept or data send fails with category
C<pagi.disconnected> and the scope's C<disconnect_reason> as the first
detail. A successful send cannot establish that the peer got the bytes.
The server may finish acceptance before middleware finishes its own work.
If that wrapped send succeeds, the session existed even if the client
has since left.

Sending data before acceptance, after a local close or after a clean peer
Close is a sequencing error. An optional notification can handle its own
failure.
    eval { await $ws->send_json($notice); 1 }
        or warn "Notification failed: $@";

=head2 receive, receive_text, receive_bytes, receive_json

C<await $ws-E<gt>receive> returns the message event, or C<undef> on
disconnect. C<receive_text> and C<receive_bytes> skip frames of the other
kind. Empty strings are messages. Test with C<defined>. C<receive_json>
parses a text message as JSON; both a JSON C<null> and disconnect return
C<undef>. Use C<each_json> when the application needs to distinguish them.

=head2 each_message, each_text, each_bytes, each_json

    await $ws->each_json(async sub ($order) {
        await $ws->send_json({ received => $order });
    });

The loop awaits the current callback even if the peer leaves. It checks
the connection before dispatching the next message. Bound long waits in
your handler or arrange a wakeup for a private reader.
See L</Stop waiting for application work when the peer leaves>.

Give C<each_message> a callback that
takes an event, or use a typed loop for a payload. A plain callback can
return any ordinary Perl value. If it returns a Future, the loop waits
for it before reading again. A callback failure fails the loop.
See F<examples/websocket/echo.pl> for an C<each_message> callback that
echoes text and binary messages and closes on the text command C<bye>.

When a callback awaits C<close>, the loop stops reading. If another
task closes the socket during a read, the loop discards that result.

=head2 handle_invalid_json

C<each_json> calls this method with the text and decoder error when a message
is malformed. The default closes with 1007. Override it in a subclass or
pass C<< on_invalid_json => sub { ... } >> after the message callback to
handle one loop differently. Reading continues if the socket is still open.

=head2 keepalive and flow control

C<await $ws-E<gt>keepalive($interval, $timeout)> asks the server to
manage ping/pong. Intervals are in seconds. Zero disables the timer.
The timeout is optional. Await each send to let the server pace the
writer. For a look at the outbound buffer, see L</Watching the transport>.

=head1 COOKBOOK

=head2 Watching the transport

Suppose a dashboard can skip stale readings from an asynchronous
source C<$sensor>. Check the queued byte count before sending another
update. Without a transport the count is unknown, so this example just
awaits each send.

    my $transport = $ws->transport;
    # This private sensor subscription wakes a pending read on stop.
    $ws->connection->on_end(sub { $sensor->stop });
    while ($ws->is_connected) {
        my $reading = await $sensor->next;
        last unless $ws->is_connected && defined $reading;
        next if $transport && $transport->buffered_amount > 32_768;
        await $ws->send_json($reading);
    }
    await $ws->close if $ws->is_connected;

If your server supports watermark callbacks and the sensor can pause,
register these before the loop and omit the line that skips readings.

    $transport->on_high_water(sub { $sensor->pause });
    $transport->on_drain(sub { $sensor->resume });

Here one subscription lasts for the whole socket. If the dashboard can
switch sensors, save the registrations from all three calls and call
C<remove> on each before releasing the old subscription. See
L<PAGI::Spec::Www/Removing a callback>.

=head2 Stop waiting for application work when the peer leaves

Here the catalog owns the lookup and observes any failure even if all
its customers leave. Each handler can stop waiting independently.

    use Future::Ready qw(select_ready);

    my $end = $ws->connection->end_future;
    await $ws->each_text(async sub ($sku) {
        my $lookup = $catalog->lookup($sku);
        await select_ready($lookup, $end);
        return unless $ws->is_connected;
        await $ws->send_json($lookup->get);
    });

Reuse the same end observer for every message. L<Future::Ready> borrows
both inputs, so a completed lookup leaves that observer available.
Check the socket before replying. Await the send separately so
middleware can finish and report errors even after the tab closes.
For outgoing feeds, choose C<send_text>, C<send_bytes> or C<send_json>
explicitly. Keep one owner of local Close. A local Close can leave the
handshake active, so stop an idle feed read explicitly when choosing to
close. A peer Close needs no second application Close.

For work that must finish, such as recording the order, await it directly.
Give it an appropriate timeout. Cleanup waits for the handler to return.
L<PAGI::App::Endpoint::WebSocket> provides an awaited C<on_disconnect>
hook for applications using endpoint classes.

=head2 Stop a feed with a text command

In F<examples/websocket/feed.pl> one reader waits for C<bye> for the
whole session. The reader and the connection can each wake the timer.
The feed uses L<PAGI::Utils/elapsed> for each private interval.

    use Future::Ready qw(select_ready);

    my $command = wait_for_bye($ws);
    my $stop = select_ready($command, owned => [$ws->connection->end_future]);
    while ($ws->is_connected && !$stop->is_ready) {
        my $item = await $feed->next_item($stop);
        last unless $ws->is_connected && defined $item;
        await $ws->send_json($item);
    }
    await $command;

This shows the normal path for a feed that runs until stopped. In the
full example C<send_ticks> uses L<PAGI::Utils/with_cleanup> to wait for
the command reader even if a send fails while middleware handles C<bye>.
The handler then releases the subscription, even if the reader failed.

=head2 One reader, several senders

Use one reader for an accepted socket. C<each_text> consumes and skips
binary messages, so a second reader cannot reliably pick them up. To
handle both kinds, use C<each_message> and test which payload is defined.
An empty string or the text C<0> is still a message.

    await $ws->each_message(async sub ($event) {
        if (defined $event->{text}) {
            await $ws->send_text($event->{text});
        } else {
            await $ws->send_bytes($event->{bytes});
        }
    });

Other producers can send through the same socket. Here the room's
C<publish> method awaits the Futures returned by its subscribers, and
C<subscribe> returns an asynchronous unsubscribe callback.

    use PAGI::Utils qw(with_cleanup);

    my $unsubscribe = $room->subscribe(async sub ($notice) {
        return unless $ws->is_connected;
        await $ws->send_json($notice);
    });
    await with_cleanup($ws->connection, async sub {
        await $ws->each_text(async sub ($notice) {
            await $room->publish($notice);
        });
        await $ws->close if $ws->is_connected;
    }, sub { $unsubscribe->() });

For a publisher that ignores callback results, hand notifications to an
awaited consumer. L<PAGI::SSE/Follow a live feed> shows how to do this.

If C<$room> stores callbacks in memory, only sockets in the publishing
worker hear the message. For a room spanning several workers or hosts,
send the notice through a shared topic. Each worker invokes its local
callbacks for that room.

=head2 Give a room socket its route parameter

    package Chat::Socket {
        use v5.40;
        use parent 'PAGI::WebSocket';
        sub prepare ($self, $args) {
            $self->SUPER::prepare($args);
            $self->{room} = $self->path_param('room');
        }
        sub room ($self) { return $self->{room} }
    }

Construct the subclass after the route has populated C<path_params>.
To wrap either callback, read or replace C<< $args->{receive} >> or
C<< $args->{send} >> B<before> calling C<SUPER::prepare($args)>.
This release first stores those private callbacks in C<prepare>.
Subclasses that previously read the object's private fields on entry
should now use the arguments.

=cut

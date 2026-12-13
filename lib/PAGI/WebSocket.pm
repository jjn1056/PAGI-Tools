package PAGI::WebSocket;
use strict;
use warnings;
use namespace::autoclean;
use parent 'PAGI::HTTPConnection::_Protocol';
use Carp qw(croak);
use Future::AsyncAwait;
use Future;
use PAGI::Headers ();
use PAGI::Utils ();

sub _initial_state { 'connecting' }
sub _open_state { 'connected' }

sub prepare {
    my ($self, $args) = @_;
    my $type = $self->scope->{type} // '';
    croak "PAGI::WebSocket requires scope type 'websocket', got '$type'"
        unless $type eq 'websocket';
    $self->SUPER::prepare($args);
    return;
}

sub subprotocols { return $_[0]->scope->{subprotocols} // [] }
sub close_code   { return $_[0]->connection->close_code }
sub close_reason { return $_[0]->connection->close_reason }

sub _byte_string {
    my ($bytes) = @_;
    return utf8::downgrade($bytes, 1) ? $bytes : undef;
}

# Accept the WebSocket connection
async sub accept {
    my ($self, %opts) = @_;
    return $self if $self->connection_state eq 'closing';

    return $self if $self->is_closed;
    croak 'WebSocket is refusing the connection' if $self->{_refusing};
    croak 'WebSocket accept already attempted' if $self->{_accept_attempted};
    croak 'WebSocket accept requires an unanswered request' if $self->connection->response_started;

    my $event = {
        type => 'websocket.accept',
    };
    $event->{subprotocol} = $opts{subprotocol} if exists $opts{subprotocol};
    if (exists $opts{headers}) {
        $event->{headers} = PAGI::Headers->as_pairs($opts{headers});
    }

    await $self->_send_handshake($event);
    return $self;
}

# Close the WebSocket connection
sub close {
    my ($self, @args) = @_;
    # A refusal is already this helper's answer.
    return Future->done($self) if $self->{_refusing};
    return $self->_close_result if $self->{_close_send};
    return Future->done if $self->is_closed;
    # Before accept the scope is an HTTP exchange: refusing it is deny's job.
    croak 'WebSocket close is only valid after accept; use deny'
        unless $self->is_connected;
    my ($code, $reason) = @args;
    if (defined $reason) {
        defined($reason = PAGI::Utils::_string_value($reason))
            or croak 'close reason must be a string or an object that overloads stringification';
    }
    return $self->_send_close({
        type => 'websocket.close', code => $code // 1000, reason => $reason // '',
    });
}

# Delegate the handshake refusal to a public PAGI application. Valid only
# before accept.
async sub deny {
    my ($self, @targets) = @_;
    await $self->_refuse('WebSocket deny', @targets);
    return $self;
}

# Choose the HTTP refusal or WebSocket close appropriate to this handshake.
async sub close_or_deny {
    my ($self, $code, $reason, $response) = @_;
    return $self if $self->is_closed || $self->{_refusing};
    if ($self->connection_state eq 'connecting') {
        croak 'Wait for WebSocket accept to finish' if $self->{_reply};
        return $self if $self->connection->response_started;
        require PAGI::Response::Text;
        await $self->deny($response // PAGI::Response::Text->new(
            content => (defined($reason) && length($reason) ? $reason : 'Forbidden'), status => 403,
        ));
        return $self;
    }
    await $self->close($code, $reason);
    return $self;
}

sub _require_accepted {
    my ($self) = @_;
    croak "Cannot send on closed WebSocket" if $self->is_closed || $self->connection_state eq 'closing';
    croak 'WebSocket requires a completed accept' unless $self->is_connected;
}

# Send text message
async sub send_text {
    my ($self, $text) = @_;

    $self->_require_accepted;
    defined($text = PAGI::Utils::_string_value($text))
        or croak 'send_text requires a string or an object that overloads stringification';

    await $self->_forward_send({
        type => 'websocket.send',
        text => $text,
    });

    return $self;
}

# Send binary message
async sub send_bytes {
    my ($self, $bytes) = @_;

    $self->_require_accepted;
    defined($bytes = PAGI::Utils::_string_value($bytes))
        or croak 'send_bytes requires a string or an object that overloads stringification';
    defined($bytes = _byte_string($bytes))
        or croak 'send_bytes must be encoded bytes: it contains a character above 0xFF; encode text first, or use send_text';

    await $self->_forward_send({
        type  => 'websocket.send',
        bytes => $bytes,
    });

    return $self;
}

# Send JSON-encoded message
async sub send_json {
    my ($self, $data) = @_;

    $self->_require_accepted;

    my $json = $self->json_codec->encode($data);

    await $self->_forward_send({
        type => 'websocket.send',
        text => $json,
    });

    return $self;
}

sub try_send_text  { my $self = shift; return $self->_try_send('send_text', @_) }
sub try_send_bytes { my $self = shift; return $self->_try_send('send_bytes', @_) }

# Receive methods

async sub _receive_event {
    my ($self) = @_;
    my $event = await $self->{receive}->();
    return undef unless defined $event;
    return undef if $event->{type} eq 'websocket.disconnect' || $event->{type} eq 'http.disconnect';
    return $event;
}

async sub receive {
    my ($self) = @_;
    return undef if $self->is_closed;
    $self->_require_accepted unless $self->connection_state eq 'closing';

    # The handshake event may still be queued after accept.
    while (my $event = await $self->_receive_event) {
        return $event unless $event->{type} eq 'websocket.connect';
    }
    return undef;
}

async sub receive_text {
    my ($self) = @_;

    while (1) {
        my $event = await $self->receive;
        return undef unless $event;

        # Skip non-receive events and binary frames
        next unless $event->{type} eq 'websocket.receive';
        next unless defined $event->{text};

        return $event->{text};
    }
}

async sub receive_bytes {
    my ($self) = @_;

    while (1) {
        my $event = await $self->receive;
        return undef unless $event;

        # Skip non-receive events and text frames
        next unless $event->{type} eq 'websocket.receive';
        next unless defined $event->{bytes};

        return $event->{bytes};
    }
}

async sub receive_json {
    my ($self) = @_;

    my $text = await $self->receive_text;
    return undef unless defined $text;

    return $self->json_codec->decode($text);
}

async sub _each_message {
    my ($self, $callback) = @_;
    my $in_loop;
    await $self->connection->run_until_end(async sub {
        $in_loop = 1;
        $self->_require_accepted if $self->connection_state eq 'connecting';
        while ($self->is_connected) {
            my $event = await $self->_receive_event;
            last unless $event && $self->is_connected;
            next unless $event->{type} eq 'websocket.receive';
            await Future->wrap(scalar $callback->($event));
        }
        $in_loop = 0;
        return;
    });
    # The peer can finish the handshake while send middleware is still
    # working. Only an interrupted loop needs to rejoin the close.
    await $self->_close_result if $in_loop && $self->{_close_send};
    return;
}

sub each_message { shift->_each_message(@_) }

sub each_text {
    my ($self, $callback) = @_;
    return $self->_each_message(sub {
        my ($event) = @_;
        return unless defined $event->{text};
        return $callback->($event->{text});
    });
}

sub each_bytes {
    my ($self, $callback) = @_;
    return $self->_each_message(sub {
        my ($event) = @_;
        return unless defined $event->{bytes};
        return $callback->($event->{bytes});
    });
}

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

# Keepalive support using WebSocket protocol-level ping/pong (RFC 6455)
# Sends websocket.keepalive event to server - loop-agnostic, server handles timers
async sub keepalive {
    my ($self, $interval, $timeout) = @_;
    return $self if $self->is_closed || $self->{_refusing} || $self->connection_state eq 'closing';
    $self->_require_accepted;

    $interval //= 0;

    my $event = {
        type     => 'websocket.keepalive',
        interval => $interval,
    };
    $event->{timeout} = $timeout if defined $timeout;

    await $self->_forward_send($event);

    return $self;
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
        await $ws->close if $ws->is_connected;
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
a C<pagi.connection> implementing the PAGI 0.7 connection contract.
Use one WebSocket object per scope. Pass it to handlers and broadcasters.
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

=head2 deny, close_or_deny

Before acceptance, send an HTTP response to the client:

    await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'Members only'));

Supply a response or an application object with C<to_app>. The refusal
runs on the original scope, receive and send. A bare handler sub is rejected.
C<close_or_deny($code, $reason, $response)> chooses the action allowed by
the handshake. Its default refusal is a 403; after accept it closes with
the supplied code and reason. Await a pending accept before calling it.
If accept failed after the response started, or if the peer has gone,
it returns without sending another event.

=head2 close

C<await $ws-E<gt>close(1000, 'done')> waits for the local close send.
The defaults are 1000 and an empty reason. Concurrent closes join one send.
The client may still be completing its half of the handshake.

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

Await one send. C<send_text> takes a Perl character string. C<send_bytes>
takes octets. C<send_json> serializes the supplied Perl value to characters
in a WebSocket text event. The server handles UTF-8 on the wire.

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

=head2 try_send_text, try_send_bytes, try_send_json

Each returns a Future resolving to true on a successful send, false if the
helper cannot send or the send fails. A send failure goes to C<on_error>.
Await that Future, or return it to a caller that will await it. Multiple
producers can issue sends in call order. Cancelling a waiter leaves a send
already handed to the server in progress.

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

Each loop runs its receives and callbacks under one
C<< $ws->connection->run_until_end >>. Scope end cancels pending session
work, including a Future the message callback is awaiting. The loops
leave ordinary close to the caller. Give C<each_message> a callback that
takes an event, or use a typed loop for a payload. A plain callback can
return any ordinary Perl value. If it returns a Future, the loop waits
for it before reading again. A callback failure fails the loop.
See F<examples/websocket/echo.pl> for an C<each_message> callback that
echoes text and binary messages and closes on the text command C<bye>.

When a callback calls C<close>, the loop stops reading. If the peer
answers while send middleware is still working, the loop waits for
that send and reports any failure. A close error the callback has
already handled stays handled.

If another task calls C<close> while a read is pending, the loop
discards the result when the read settles.

=head2 handle_invalid_json

C<each_json> calls this method with the text and decoder error when a message
is malformed. The default closes with 1007. Override it in a subclass or
pass C<< on_invalid_json => sub { ... } >> after the message callback to
handle one loop differently. Reading continues if the socket is still open.

=head2 on_error

    $ws->on_error(sub ($socket, $error) {
        warn "Notification on " . $socket->path . " failed: $error";
    });

A failed C<try_send_text>, C<try_send_bytes> or C<try_send_json> calls
each handler with C<($ws, $error)> and waits for it before calling the
next. If a handler fails, the helper warns and continues. The send returns
false. A socket that can no longer send returns false quietly.

C<on_error> returns the socket. You can register a handler before
C<accept>. The socket releases its handlers at scope end.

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
    await $ws->connection->run_until_end(async sub {
        while (defined(my $reading = await $sensor->next)) {
            next if $transport && $transport->buffered_amount > 32_768;
            await $ws->send_json($reading);
        }
    });

If your server supports both watermark callbacks and the sensor can
pause, stop the source instead of dropping readings.

    my $transport = $ws->transport;
    $transport->on_high_water(sub { $sensor->pause });
    $transport->on_drain(sub { $sensor->resume });

    await $ws->connection->run_until_end(async sub {
        while (defined(my $reading = await $sensor->next)) {
            await $ws->send_json($reading);
        }
    });

In both examples C<run_until_end> stops a pending sensor read when
the connection ends. After the loop, C<< await $ws->close if $ws->is_connected >>.

Wait for C<on_drain> to resume the sensor. The buffer can fall below
the high watermark while the server is still waiting for it to reach
the low watermark. See L<PAGI::Spec::Www/Transport Flow Control>.

=head2 Stop waiting for application work when the peer leaves

A message can start work that has nothing to do with the network. Here
C<$catalog> is the application's async product lookup service:

    await $ws->each_text(async sub ($sku) {
        my $product = await $catalog->lookup($sku);
        await $ws->send_json($product);
    });

If the connection ends during the lookup, the loop cancels the callback.
Whether cancellation stops the actual query depends on the lookup Future.
Await cleanup in the application after the loop, including when a handler
throws. L<PAGI::App::Endpoint::WebSocket> provides an awaited
C<on_disconnect> hook for applications using endpoint classes.

For a session that reads individual messages or awaits another source,
wrap the whole operation in C<< $ws->connection->run_until_end(async sub { ... }) >>.
That call resolves without a value. After it returns successfully, send
one close if C<< $ws->is_connected >>. F<examples/websocket/echo.pl>
demonstrates text, binary, and a client command to finish the session.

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

    my $unsubscribe = $room->subscribe(sub ($notice) {
        return $ws->try_send_json($notice);
    });
    my $ok = eval {
        await $ws->each_text(async sub ($notice) {
            await $room->publish($notice);
        });
        await $ws->close if $ws->is_connected;
        1;
    };
    my $error = $@;
    await $unsubscribe->();
    die $error unless $ok;

For a publisher that ignores callback results, hand notifications to an
awaited consumer. L<PAGI::SSE/Follow a live feed> shows how to do this.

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

=cut

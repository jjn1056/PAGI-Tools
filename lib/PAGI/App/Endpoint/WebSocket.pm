package PAGI::App::Endpoint::WebSocket;

use v5.24;
use warnings;
use parent 'PAGI::App::Endpoint::_Protocol';
use Future::AsyncAwait;
use PAGI::WebSocket ();

sub encoding { 'text' }

async sub on_connect {
    my ($self, $ws) = @_;
    await $ws->accept;
}

sub _new_stream {
    my ($self, $scope, $receive, $send) = @_;
    return PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
}

my %reader = (text => 'each_text', bytes => 'each_bytes', json => 'each_json');

async sub _while_open {
    my ($self, $ws) = @_;
    return await $self->SUPER::_while_open($ws) unless $self->can('on_receive');
    my $each = $reader{$self->encoding} // 'each_text';
    await $ws->$each(async sub {
        my ($message) = @_;
        await $self->on_receive($ws, $message);
    });
    await $ws->close if $ws->is_connected;
}

sub _disconnect_args {
    my ($self, $ws, $handler_failed) = @_;
    return $handler_failed ? 1011 : ($ws->close_code // 1000);
}

1;

__END__

=head1 NAME

PAGI::App::Endpoint::WebSocket - Handle an accepted WebSocket session with async methods

=head1 SYNOPSIS

    use v5.40;
    use PAGI::App::URLMap;

    package Room {
        use parent 'PAGI::App::Endpoint::WebSocket';
        use Class::Tiny { members => sub { {} } };
        use Future::AsyncAwait;
        use Scalar::Util qw(refaddr);

        async sub on_connect ($self, $ws) {
            await $ws->accept;
            $self->members->{refaddr($ws)} = 1 if $ws->is_connected;
        }

        async sub on_receive ($self, $ws, $text) {
            await $ws->send_json({ echo => $text, members => scalar keys %{$self->members} });
        }

        async sub on_disconnect ($self, $ws, $code) {
            delete $self->members->{refaddr($ws)};
        }
    }

    my $map = PAGI::App::URLMap->new;
    $map->mount('/room' => Room->new);
    $map->to_app;

Save the application as F<websocket.pl> and start it in one terminal.

    pagi-server -Ilib --workers 1 --app websocket.pl --port 5000

Connect from another terminal.

    websocat ws://127.0.0.1:5000/room

Type hello and press Enter. Open a second connection and send hello again
to see the member count rise from 1 to 2 in the JSON reply.

=head1 DESCRIPTION

C<< $endpoint->to_app >> returns the PAGI application for that instance.
Each call creates one L<PAGI::WebSocket> and passes it to every hook for
that session. The mount above shares one endpoint across connections.
Keep per-connection resources keyed by socket on a shared instance, or
construct a separate instance for each connection.

The example counts open sockets in one worker. Two tabs on the same
worker count as two members, even for the same user. If the tabs reach
different workers, each worker counts one. C<refaddr($ws)> identifies
the live socket only within its process.

For a room spanning workers or hosts, keep the sockets local and share
room membership using IDs that all workers recognize. To broadcast a
message, publish it to every worker with members in that room. Each
worker writes to its own sockets.

=head1 METHODS

=head2 on_connect($ws)

The default async method accepts the connection. Override it to choose a
subprotocol, send a welcome message or deny admission with an HTTP response.
Await the handshake before registering session resources. If acceptance
fails, the hook owns any resources it acquired before the handshake.
A refusal establishes no session. Middleware that answers with HTTP in
place of an accept must stop dispatch or fail the wrapped accept send.
Returning success would tell the endpoint it owns a session.

=head2 on_receive($ws, $message)

Define an async method to handle incoming messages. Dispatch awaits it
before reading another message. C<encoding> selects C<text> (the default),
C<bytes>, or C<json>. The loops and JSON decoding
follow L<PAGI::WebSocket/each_message, each_text, each_bytes, each_json>.
An endpoint without this hook waits for its accepted connection to end.

=head2 on_disconnect($ws, $code)

After successful acceptance, dispatch calls this async hook once and awaits
it before returning. The default completes immediately. Dispatch lets
C<on_connect> and the current C<on_receive> finish before cleanup, even
if the peer leaves. Bound long waits in your hooks. To stop waiting for
a shared lookup on disconnect, see
L<PAGI::WebSocket/Stop waiting for application work when the peer leaves>.

The server can wait for the application during graceful shutdown up to its
shutdown deadline. Explicit cancellation of the application Future can
interrupt cleanup.

On ordinary exit the argument is the peer's close code, falling back to
1000 if a local close has no peer reply yet. A drop without a peer Close
gives the hook 1006, whether the reader observed it or a write failed
with C<pagi.disconnected> and the scope's reason. Dispatch awaits cleanup
before propagating the failed write.

An independent handler exception gives the hook 1011 even if the peer
has since left. Read the peer's code and text separately from
C<< $ws->close_code >> and C<< $ws->close_reason >>.

If cleanup fails on an ordinary exit or while handling a disconnect,
its error reaches the caller. If a handler fault and cleanup both fail,
dispatch warns about cleanup and propagates the original handler error.

=cut

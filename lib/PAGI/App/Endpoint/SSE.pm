package PAGI::App::Endpoint::SSE;

use v5.24;
use warnings;
use parent 'PAGI::App::Endpoint::_Protocol';
use Future::AsyncAwait;
use PAGI::SSE ();

sub keepalive_interval { 0 }

sub _new_stream {
    my ($self, $scope, $receive, $send) = @_;
    return PAGI::SSE->new(scope => $scope, receive => $receive, send => $send,
        keepalive_interval => $self->keepalive_interval);
}

async sub on_connect {
    my ($self, $sse) = @_;
    await $sse->start;
}

sub _disconnect_args {
    my ($self, $sse) = @_;
    return ($sse->disconnect_reason, $sse->disconnect_detail);
}

1;

__END__

=head1 NAME

PAGI::App::Endpoint::SSE - Serve an event stream with connect and disconnect hooks

=head1 SYNOPSIS

    use v5.40;
    use PAGI::App::URLMap;

    package Presence {
        use parent 'PAGI::App::Endpoint::SSE';
        use Class::Tiny { watchers => sub { {} } };
        use Future;
        use Future::AsyncAwait;
        use Scalar::Util qw(refaddr);

        sub keepalive_interval { 20 }

        async sub publish_count ($self) {
            my @streams = values %{$self->watchers};
            my @sends = map { $_->send_text(scalar @streams, event => 'presence') } @streams;
            await Future->wait_all(@sends);
            for my $send (@sends) {
                warn "Presence update failed: " . $send->failure if $send->is_failed;
            }
        }

        async sub on_connect ($self, $sse) {
            await $sse->start;
            return unless $sse->is_started;
            $self->watchers->{refaddr($sse)} = $sse;
            await $self->publish_count;
        }

        async sub on_disconnect ($self, $sse, $reason, $detail) {
            return unless delete $self->watchers->{refaddr($sse)};
            await $self->publish_count;
        }
    }

    # The count is local to this worker.
    my $map = PAGI::App::URLMap->new;
    $map->mount('/presence' => Presence->new);
    $map->to_app;

Save the application as F<sse.pl> and start it in one terminal.

    pagi-server -Ilib --workers 1 --app sse.pl --port 5000

Connect from another terminal.

    curl -N -H 'Accept: text/event-stream' http://127.0.0.1:5000/presence

Open a second curl connection to see both subscribers receive a presence
event with data 2. Stop one curl and the remaining subscriber receives 1.

=head1 DESCRIPTION

Mount an instance with C<to_app>. Each request gets its own L<PAGI::SSE>.
A mounted endpoint can serve several subscribers at once. Keying a
subscription by C<refaddr($sse)> lets C<on_disconnect> find the one to
release. That works independently in each worker.

The example counts the streams in this endpoint's C<watchers> hash.
Each worker has its own hash, even on the same host. If two tabs reach
different workers, each sees a count of 1. For a site-wide count, combine the
workers' counts and publish the total back to each worker. Each worker
sends that total to its own streams. See
L<PAGI::SSE/Broadcast one job's progress to several tabs>.

=head1 METHODS

=head2 on_connect($sse)

The default starts the stream. An override gets the unanswered request.
Call C<< await $sse->start >> before sending events or registering a
subscription. To refuse the request, return C<< await $sse->decline($response) >>.
See L<PAGI::SSE/REQUEST AND HANDSHAKE>.

An override must start or decline a live request. Middleware that
answers with HTTP in place of C<sse.start> must stop dispatch or fail
the wrapped start send. Returning success would tell the endpoint a
session exists.

Returning from the hook with a started stream keeps it open until the
client leaves. For a finite stream, await the final event and
C<< await $sse->close >> in the hook.

Dispatch waits for the hook to finish if the subscriber leaves. Give
external work a timeout. After a successful start, use
C<< await $sse->pipe_from($subscription) >> to forward text messages.
For JSON or named events, pass a C<via> callback that returns the send
Future. See L<PAGI::SSE/pipe_from>.

Keep each subscription with its own stream. If a read can wait
indefinitely, arrange to wake it
on C<on_end> as shown in L<PAGI::SSE/Follow a live feed>. Release it
in C<on_disconnect> after the last send settles.

=head2 on_disconnect($sse, $reason, $detail)

After a successful start, dispatch awaits this hook once when the client
leaves, the endpoint closes the stream, or the handler fails. The default
is an async no-op. A refusal or a failed C<sse.start> send creates no
session. Setup owns any resources acquired before that send succeeds.
A failed initial keepalive comes after the session starts, so dispatch
still awaits the hook.

The last two arguments come from the connection. A client disconnect can
supply C<client_closed> and diagnostic detail. Both can be undefined on a
clean close or when a handler fails while the peer is still connected.
An interrupted write propagates after cleanup, including its
C<pagi.disconnected> category and all details. If cleanup fails on a
normal exit or while handling a disconnect, the cleanup error reaches
the caller. If a handler fault and cleanup both fail independently,
dispatch warns about cleanup and preserves the handler error.

The application Future includes this hook, so graceful shutdown can wait
for an asynchronous unsubscribe within the server's shutdown deadline.
Explicit cancellation of the application Future can interrupt the hook.

=head2 keepalive_interval

Seconds between server-generated comments. Override this method to enable
keepalive for every stream this endpoint starts. The default is zero.
C<start> awaits the keepalive request after the server accepts the stream,
including when an override of C<on_connect> supplies custom headers.

=head1 SEE ALSO

L<PAGI::SSE>, L<PAGI::App::Endpoint::HTTP>, L<PAGI::App::Endpoint::WebSocket>.
F<examples/endpoint/sse.pl> shows two subscribers sharing one endpoint.

=cut

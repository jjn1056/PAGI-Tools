package PAGI::App::Endpoint::_Protocol;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Future ();
use Future::AsyncAwait;

async sub on_disconnect { return }

sub to_app {
    my ($self) = @_;
    Carp::croak('to_app requires an endpoint instance') unless ref $self;
    return $self->SUPER::to_app;
}

async sub _connect {
    my ($self, $stream) = @_;
    my $hook = $self->on_connect($stream);
    unless ($hook->is_ready) {
        # Observe admission without cancelling it until we know what the
        # peer interrupted. A handshake, refusal or local close can still
        # be unwinding through middleware after the transport ends.
        await Future->wait_any(Future->wait_all($hook->without_cancel),
                               $stream->connection->end_future);
        unless ($hook->is_ready) {
            if (my $pending = $stream->_pending_protocol_reply) {
                await Future->wait_all($pending);
            }
            $hook->cancel unless $hook->is_ready;
        }
    }
    if ($hook->is_cancelled) {
        return unless $stream->connection->is_connected;
        die "on_connect was cancelled\n";
    }
    await $hook;
}

async sub _while_open {
    my ($self, $stream) = @_;
    await $stream->connection->end_future;
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $stream = $self->_new_stream($scope, $receive, $send);
    return unless $stream->connection->is_connected;
    my $handled = eval {
        await $self->_connect($stream);
        await $self->_while_open($stream) if $stream->is_connected;
        1;
    };
    my $handler_error = $@;
    if ($stream->_was_accepted) {
        my $cleaned = eval {
            await $self->on_disconnect($stream, $self->_disconnect_args($stream, $handled));
            1;
        };
        unless ($cleaned) {
            my $cleanup_error = $@;
            die $cleanup_error if $handled;
            warn ref($self) . " on_disconnect failed: $cleanup_error";
        }
    }
    die $handler_error unless $handled;
    return;
}

1;

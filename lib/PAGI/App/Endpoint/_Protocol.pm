package PAGI::App::Endpoint::_Protocol;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Future::AsyncAwait;
use PAGI::Utils ();

async sub on_disconnect { return }

sub to_app {
    my ($self) = @_;
    Carp::croak('to_app requires an endpoint instance') unless ref $self;
    return $self->SUPER::to_app;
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
        await $self->on_connect($stream);
        await $self->_while_open($stream) if $stream->is_connected;
        1;
    };
    my $handler_error = $@;
    if ($stream->_was_accepted) {
        my $handler_failed = !$handled
            && !PAGI::Utils::_interrupted($handler_error, $stream->disconnect_reason);
        my $cleaned = eval {
            await $self->on_disconnect($stream, $self->_disconnect_args($stream, $handler_failed));
            1;
        };
        unless ($cleaned) {
            my $cleanup_error = $@;
            die $cleanup_error unless $handler_failed;
            warn ref($self) . " on_disconnect failed: $cleanup_error";
        }
    }
    die $handler_error unless $handled;
    return;
}

1;

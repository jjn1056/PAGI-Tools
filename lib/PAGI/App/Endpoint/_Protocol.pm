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
    await PAGI::Utils::with_cleanup($stream->connection, async sub {
        await $self->on_connect($stream);
        await $self->_while_open($stream) if $stream->is_connected;
    }, async sub {
        my ($outcome) = @_;
        return unless $stream->_was_accepted;
        my @args = $self->_disconnect_args($stream, $outcome eq 'failed');
        await $self->on_disconnect($stream, @args);
    }, ref($self) . ' on_disconnect');
    return;
}

1;

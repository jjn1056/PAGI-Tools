#!/usr/bin/env perl
# pagi-server -Ilib --workers 1 --app examples/endpoint/sse.pl --port 5000
# curl -N -H 'Accept: text/event-stream' http://127.0.0.1:5000/presence
# Open a second curl connection to see both subscribers receive a presence
# event with data 2. Stop one curl and the remaining subscriber receives 1.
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
        my @sends = map { $_->try_send_event(event => 'presence', data => scalar @streams) } @streams;
        await Future->needs_all(@sends);
    }

    async sub on_connect ($self, $sse) {
        await $sse->start;
        return unless $sse->is_started;
        $sse->on_error(sub ($stream, $error) {
            warn "Broadcast to " . $stream->root_path . " failed: $error";
        });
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

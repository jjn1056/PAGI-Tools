#!/usr/bin/env perl
# pagi-server -Ilib --workers 1 --app examples/endpoint/sse.pl --port 5000
# curl -N -H 'Accept: text/event-stream' http://127.0.0.1:5000/presence
# Open a second curl connection to see both subscribers receive a presence
# event with data 2. Stop one curl and the remaining subscriber receives 1.
# Each worker has its own watchers hash. If the two connections reach
# different workers, both see 1. See "Why run one worker?" in examples/README.md.
# For a separate subscription per client, try:
# curl -N -H 'Accept: text/event-stream' http://127.0.0.1:5000/feed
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

# /feed gives each visitor a fresh subscription to a periodic bulletin.
package Bulletin {
    use Future::AsyncAwait;
    use Future::IO;
    use PAGI::Utils qw(elapsed);

    sub subscribe ($class, $end) { bless { number => 0, end => $end }, $class }
    async sub next_item ($self) {
        return undef if $self->{number} && !await elapsed(sub { Future::IO->sleep(2) }, until => $self->{end});
        return 'bulletin ' . ++$self->{number};
    }
    async sub unsubscribe ($self) { warn "bulletin unsubscribed\n" }
}

package Bulletins {
    use parent 'PAGI::App::Endpoint::SSE';
    # Each worker can look up its own subscriptions for on_disconnect.
    use Class::Tiny { subscriptions => sub { {} } };
    use Future::AsyncAwait;
    use Scalar::Util qw(refaddr);

    async sub on_connect ($self, $sse) {
        await $sse->start;
        return unless $sse->is_started;
        my $feed = $self->subscriptions->{refaddr($sse)} = Bulletin->subscribe($sse->connection->end_future);
        await $sse->pipe_from($feed);
        await $sse->close;
    }

    async sub on_disconnect ($self, $sse, $reason, $detail) {
        return unless my $feed = delete $self->subscriptions->{refaddr($sse)};
        await $feed->unsubscribe;
    }
}

my $map = PAGI::App::URLMap->new;
$map->mount('/presence' => Presence->new);
$map->mount('/feed' => Bulletins->new);
$map->to_app;

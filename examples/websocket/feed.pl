#!/usr/bin/env perl
# pagi-server -Ilib --app examples/websocket/feed.pl --port 5000
# websocat ws://localhost:5000/feed    # type bye to stop the feed
use v5.40;
use Future;
use Future::AsyncAwait;
use PAGI::WebSocket;

package Ticks {
    use Future::AsyncAwait;
    use Future::IO;
    use PAGI::Utils qw(elapsed);

    sub subscribe ($class) { bless { count => 0 }, $class }
    async sub next_item ($self, $stop) {
        return undef unless await elapsed(sub { Future::IO->sleep(1) }, until => $stop);
        return { tick => ++$self->{count} };
    }
    async sub unsubscribe ($self) { warn "ticks unsubscribed\n" }
}

async sub wait_for_bye ($ws) {
    while (defined(my $text = await $ws->receive_text)) {
        return if $text eq 'bye';
    }
}

async sub ($scope, $receive, $send) {
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    await $ws->accept;
    return unless $ws->is_connected;
    my $feed = Ticks->subscribe;
    # One reader owns the command, including any middleware still processing it.
    my $command = wait_for_bye($ws);
    my $stop = Future->new;
    my $wake = sub { $stop->done unless $stop->is_ready };
    $command->on_ready($wake);
    my $registration = $ws->connection->on_end($wake);
    # Join both directions and release the subscription before reporting
    # an error. A failed audit or unsubscribe takes priority over peer loss.
    my ($interrupted, $failure);
    my $record = sub ($error) {
        my $reason = $ws->connection->disconnect_reason;
        if (defined $reason && $error isa Future::Exception
                && ($error->category // '') eq 'pagi.disconnected'
                && (($error->details)[0] // '') eq $reason) {
            $interrupted //= $error;
        } elsif (defined $failure) {
            warn $error;
        } else {
            $failure = $error;
        }
    };
    try {
        while ($ws->is_connected && !$command->is_ready) {
            my $item = await $feed->next_item($stop);
            last if !$ws->is_connected || $command->is_ready || !defined $item;
            await $ws->send_json($item);
        }
    } catch ($error) {
        $record->($error);
        # An output failure can leave the command read waiting.
        $ws->connection->abort('feed failed') if $ws->is_connected && !$command->is_ready;
    }
    $registration->remove;
    try {
        await $command;
        await $ws->close(1000) unless defined $failure || defined $interrupted;
    } catch ($error) {
        $record->($error);
    }
    try { await $feed->unsubscribe }
    catch ($error) { $record->($error) }
    die $failure if defined $failure;
    die $interrupted if defined $interrupted;
};

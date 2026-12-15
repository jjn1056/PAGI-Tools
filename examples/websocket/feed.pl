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
    my $ok = eval {
        while ($ws->is_connected && !$command->is_ready) {
            my $item = await $feed->next_item($stop);
            last if !$ws->is_connected || $command->is_ready || !defined $item;
            await $ws->send_json($item);
        }
        1;
    };
    my $error = $@;
    $registration->remove;
    # An output failure can leave a server read waiting for the next command.
    $ws->connection->abort('feed failed') if !$ok && $ws->is_connected && !$command->is_ready;
    my $joined = eval {
        await $command;
        await $ws->close(1000) if $ok && $ws->is_connected;
        1;
    };
    if (!$joined) {
        if ($ok) { $ok = 0; $error = $@ }
        else { warn $@ }
    }
    my $released = eval { await $feed->unsubscribe; 1 };
    my $cleanup_error = $@;
    if (!$ok) {
        warn $cleanup_error unless $released;
        die $error;
    }
    die $cleanup_error unless $released;
};

#!/usr/bin/env perl
# pagi-server -Ilib --app examples/websocket/feed.pl --port 5000
# websocat ws://localhost:5000/feed    # type bye to stop the feed
use v5.40;
use Future::Ready qw(select_ready);
use Future::AsyncAwait;
use PAGI::Utils qw(with_cleanup);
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

async sub send_ticks ($ws, $feed) {
    my $conn = $ws->connection;
    my $command = wait_for_bye($ws);
    my $stop = select_ready($command, owned => [$conn->end_future]);
    await with_cleanup($conn, async sub {
        while ($ws->is_connected && !$stop->is_ready) {
            my $item = await $feed->next_item($stop);
            last unless $ws->is_connected && defined $item;
            await $ws->send_json($item);
        }
    }, async sub ($outcome) {
        # Wake a blocked read if output failed. Middleware may still be handling bye.
        $conn->abort('feed failed')
            if $outcome eq 'failed' && $ws->is_connected && !$command->is_ready;
        await $command;
    });
    await $ws->close(1000) if $ws->is_connected;
}

async sub ($scope, $receive, $send) {
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    await $ws->accept;
    return unless $ws->is_connected;
    my $feed = Ticks->subscribe;
    await with_cleanup($ws->connection,
        sub { send_ticks($ws, $feed) },
        sub { $feed->unsubscribe },
    );
};

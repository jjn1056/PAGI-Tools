#!/usr/bin/env perl
# pagi-server -Ilib --app examples/websocket/feed.pl --port 5000
# websocat ws://localhost:5000/feed    # type bye to stop the feed
use v5.40;
use Future::Selector 0.05;
use Future::AsyncAwait;
use PAGI::WebSocket;

package Ticks {
    use Future::AsyncAwait;
    use Future::IO;

    sub subscribe ($class) { bless { count => 0 }, $class }
    async sub next_item ($self) {
        await Future::IO->sleep(1);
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
    my $tick;
    my $loop = (async sub {
        my $selector = Future::Selector->new;
        $selector->add(data => 'command', f => $command);
        while ($ws->is_connected && !$command->is_ready) {
            $tick = $ws->connection->cancel_on_end(sub { $feed->next_item });
            $selector->add(data => 'tick', f => $tick);

            my %ready = await $selector->select;
            last if $command->is_ready || !$ws->is_connected;
            my $item = $ready{tick}->get;
            last unless defined $item;
            await $ws->send_json($item);
        }
        # A command can finish or fail while send_json is suspended.
        $command->get if $command->is_ready;
    })->();

    # Stop an idle pull before sending Close. The command also needs
    # releasing if the feed ends or its send fails first.
    $loop->on_ready(sub {
        $tick->cancel if $tick && !$tick->is_ready;
        $command->cancel unless $command->is_ready;
    });
    my $ok = eval {
        await $loop;
        await $ws->close(1000) if $ws->is_connected;
        1;
    };
    my $error = $@;
    my $released = eval { await $feed->unsubscribe; 1 };
    my $cleanup_error = $@;
    if (!$ok) {
        warn $cleanup_error unless $released;
        die $error;
    }
    die $cleanup_error unless $released;
};

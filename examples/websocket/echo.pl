#!/usr/bin/env perl
# pagi-server --app examples/websocket/echo.pl --port 5000
# Connect with: websocat ws://localhost:5000/
# Type bye to ask the application to close.
use v5.40;
use Future::AsyncAwait;
use PAGI::WebSocket;

async sub ($scope, $receive, $send) {
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    await $ws->accept;
    await $ws->each_message(async sub ($message) {
        if (defined $message->{text}) {
            return await $ws->close(1000) if $message->{text} eq 'bye';
            await $ws->send_text($message->{text});
        } else {
            await $ws->send_bytes($message->{bytes});
        }
    });
    await $ws->close(1000) if $ws->is_connected;
};

#!/usr/bin/env perl
# pagi-server --app examples/sse/post-topic.pl --port 5000
# curl -N -H 'Accept: text/event-stream' -d builds http://localhost:5000/topics
use v5.40;
use Future::AsyncAwait;
use PAGI::SSE;
use PAGI::Response::Text;

async sub ($scope, $receive, $send) {
    my $sse = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
    my $topic = '';
    while (1) {
        my $event = await $receive->();
        return if $event->{type} eq 'sse.disconnect';
        $topic .= $event->{body} // '';
        last unless $event->{more};
    }
    return await $sse->decline(PAGI::Response::Text->new(status => 404, content => 'Unknown topic'))
        unless $topic eq 'builds';

    await $sse->start;
    await $sse->connection->run_until_end(async sub {
        await $sse->send_event(event => 'subscribed', data => $topic);
    });
    await $sse->close if $sse->is_started;
};

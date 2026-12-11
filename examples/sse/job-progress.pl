#!/usr/bin/env perl
# pagi-server --app examples/sse/job-progress.pl --port 5000
# curl -N -H 'Accept: text/event-stream' http://localhost:5000/jobs
# Add -H 'Last-Event-ID: 2' to resume after the second event.
use v5.40;
use Future::AsyncAwait;
use PAGI::SSE;
use PAGI::Response;

my @steps = qw(queued running complete);
my %resume_at = ('' => 0, '1' => 1, '2' => 2, '3' => 3);

async sub ($scope, $receive, $send) {
    my $sse = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
    my $from = $resume_at{$sse->last_event_id // ''} // 0;
    return await $sse->decline(PAGI::Response->new(status => 204)) if $from == @steps;

    await $sse->start;
    await $sse->connection->run_until_end(async sub {
        for my $i ($from .. $#steps) {
            await $sse->send_event(event => 'progress', id => $i + 1, data => $steps[$i]);
        }
    });
    await $sse->close if $sse->is_started;
};

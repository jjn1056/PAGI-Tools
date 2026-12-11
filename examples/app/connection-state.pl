#!/usr/bin/env perl
# Start the app and request / twice to see the per-worker counter advance.
#   pagi-server --app examples/app/connection-state.pl --port 5000
#   curl http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    if ($scope->{type} eq 'lifespan') {
        while (my $event = await $receive->()) {
            if ($event->{type} eq 'lifespan.startup') {
                $scope->{state}{service} = 'reports';
                $scope->{state}{metrics} = { requests => 0 };
                await $send->({ type => 'lifespan.startup.complete' });
            } elsif ($event->{type} eq 'lifespan.shutdown') {
                await $send->({ type => 'lifespan.shutdown.complete' });
                return;
            }
        }
        return;
    }
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my ($service, $metrics) = $conn->state->get_many(qw(service metrics));
    await PAGI::Response::JSON->new(content => {
        service  => $service,
        requests => ++$metrics->{requests},
    })->call($scope, $receive, $send);
};
$app;

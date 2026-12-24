#!/usr/bin/env perl
# Start the app and request / twice to see the per-worker counter advance.
#   pagi-server --workers 1 --app examples/app/connection-state.pl --port 5000
#   curl http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Lifespan;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my ($service, $metrics) = $conn->state->get_many(qw(service metrics));
    await PAGI::Response::JSON->new(content => {
        service  => $service,
        requests => ++$metrics->{requests},
    })->call($scope, $receive, $send);
};

# Each request gets a shallow copy of the state and shares the same metrics hash.
PAGI::Lifespan->wrap($app, startup => sub ($state, $) {
    die "This app needs lifespan state\n" unless defined $state;
    $state->{service} = 'reports';
    $state->{metrics} = { requests => 0 };
});

#!/usr/bin/env perl
# pagi-server -Ilib --workers 1 --app examples/response/shared-report.pl --port 5000
# Run curl http://localhost:5000/ in two terminals within five seconds.
# Interrupt the first. The other viewer still gets the report.
use v5.40;
use Future::AsyncAwait;
use Future::IO;
use Future::Interest;
use PAGI::Lifespan;
use PAGI::Response::Text;

# One report per worker, shared by visitors arriving while it runs.
my $report;
my $number = 0;

async sub build_report ($id) {
    await Future::IO->sleep(5);     # stand in for the reporting service
    return "Report $id is ready\n";
}

my $app = async sub ($scope, $receive, $send) {
    die "HTTP only\n" unless $scope->{type} eq 'http';
    my $conn = $scope->{'pagi.connection'};
    return unless $conn->is_connected;

    if (!$report || $report->is_ready) {
        $report = build_report(++$number);
        # The worker sees a late error even if every viewer has left.
        $report->on_fail(sub { warn "Report failed: $_[0]" });
    }

    my $interest = Future::Interest->new(until => $conn->end_future);
    my $text = await $interest->observe($report);
    return unless $conn->is_connected;
    await PAGI::Response::Text->new(content => $text)->call($scope, $receive, $send);
};

PAGI::Lifespan->wrap($app, shutdown => async sub ($state) {
    await $report if $report && !$report->is_ready;
});

#!/usr/bin/env perl
# pagi-server -Ilib --workers 1 --app examples/lifespan/resources.pl --port 5000
# curl http://localhost:5000/ and stop the server with Ctrl-C to see cleanup.
# Run again with PAGI_FAIL_OPEN=1 to see cleanup during startup instead.
use v5.40;
use File::Temp qw(tempdir);
use Future::AsyncAwait;
use IO::Handle ();
use PAGI::HTTPConnection;
use PAGI::Lifespan;
use PAGI::Response::Text;

my $app = async sub ($scope, $receive, $send) {
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $log = $conn->state->get('log');
    say {$log} time or die "write visit: $!";
    await PAGI::Response::Text->new(content => "Visit recorded\n")
        ->call($scope, $receive, $send);
};

PAGI::Lifespan->wrap($app, startup => sub ($state, $defer) {
    die "This app needs lifespan state\n" unless defined $state;

    my $dir = tempdir('pagi-XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $defer->(sub {
        rmdir $dir or die "rmdir $dir: $!";
        warn "Removed $dir\n";
    });
    warn "Created $dir\n";

    # For the failure demo, try opening the log in a nonexistent subdirectory.
    my $path = $ENV{PAGI_FAIL_OPEN} ? "$dir/missing/visits.log" : "$dir/visits.log";
    open my $log, '>', $path or die "open $path: $!";
    $defer->(sub {
        close $log or die "close $path: $!";
        unlink $path or die "unlink $path: $!";
        warn "Closed $path\n";
    });
    $log->autoflush(1);
    warn "Opened $path\n";
    $state->{log} = $log;
});

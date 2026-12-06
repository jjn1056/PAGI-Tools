#!/usr/bin/env perl
# Report the server's outbound queue for this request. JSON null means
# the server does not expose its queue depth.
#
#   pagi-server --app examples/app/connection-handles.pl --port 5000
#   curl http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    return unless $conn->connection->is_connected;
    my $transport = $conn->transport;
    my $queued = defined $transport ? $transport->buffered_amount : undef;
    await PAGI::Response::JSON->new(content => { queued_bytes => $queued })->call($scope, $receive, $send);
};
$app;

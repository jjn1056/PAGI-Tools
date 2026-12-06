#!/usr/bin/env perl
#   pagi-server --app examples/app/path-params.pl --port 5000
#   curl http://localhost:5000/orders/42

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;
use PAGI::Response::Text;

sub show_order ($conn) {
    return PAGI::Response::JSON->new(content => { order_id => $conn->path_param('id') });
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $response;
    if ($conn->path =~ m{\A/orders/(?<id>[0-9]+)\z}) {
        $scope->{path_params} = { %+ };
        $response = show_order($conn);
    } else {
        $response = PAGI::Response::Text->new(status => 404, content => 'Not Found');
    }
    await $response->call($scope, $receive, $send);
};

$app;

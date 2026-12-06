#!/usr/bin/env perl
# Read a search term and repeated tag filters.
#
#   pagi-server --app examples/app/query-params.pl --port 5000
#   curl 'http://localhost:5000/search?q=caf%C3%A9&tag=perl&tag=async'

use v5.40;
use Future::AsyncAwait;
use PAGI::HTTPConnection;
use PAGI::Response::JSON;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $term = $conn->query_param('q');
    my @tags = $conn->query_params->get_all('tag');
    await PAGI::Response::JSON->new(content => { q => $term, tags => \@tags })
        ->call($scope, $receive, $send);
};

$app;

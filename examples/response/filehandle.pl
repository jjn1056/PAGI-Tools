#!/usr/bin/env perl
# A response from an open handle, with PAGI::Response::Filehandle: a CSV
# made in memory, and a file you already have open. For a file you can name
# by its path, PAGI::Response::File does more (ranges, ETag, 304).
#
#   pagi-server --app examples/response/filehandle.pl --port 5000
#   curl -i http://localhost:5000/report.csv   # an in-memory CSV download, chunked: no Content-Length
#   curl -i http://localhost:5000/self         # this file, from a handle: with Content-Length

use v5.40;
use utf8;
use Future::AsyncAwait;
use PAGI::Response::Filehandle;
use PAGI::Response::Text;

my @ROWS = (['name', 'city'], ['Ada', 'London'], ['Zoë', 'Zürich']);

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';

    if ($scope->{path} eq '/report.csv') {
        my $csv = join '', map { join(',', @$_) . "\n" } @ROWS;
        utf8::encode($csv);                                    # a handle gives bytes
        open my $fh, '<', \$csv or die "can't open the report: $!\n";
        await PAGI::Response::Filehandle->new(
            fh           => $fh,
            content_type => 'text/csv; charset=utf-8',
            filename     => 'report.csv',
        )->call($scope, $receive, $send);
        close $fh;                                             # yours to close, once call returns
        return;
    }
    if ($scope->{path} eq '/self') {
        open my $fh, '<:raw', __FILE__ or die "can't open myself: $!\n";
        await PAGI::Response::Filehandle->new(fh => $fh, content_type => 'text/plain; charset=utf-8')
            ->call($scope, $receive, $send);
        close $fh;
        return;
    }
    await PAGI::Response::Text->new(status => 404, content => "Not Found\n")->call($scope, $receive, $send);
};

$app;

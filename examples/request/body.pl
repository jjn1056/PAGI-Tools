#!/usr/bin/env perl
#   pagi-server --app examples/request/body.pl --port 5000
#   curl --data-binary @README.md http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response;
use PAGI::Response::Text;
use PAGI::Utils qw(with_middleware);

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $response;
    if ($req->method eq 'POST') {
        my $bytes = await $req->body(read_size => 32 * 1024);
        $response = PAGI::Response->new(content => $bytes, content_type => 'application/octet-stream');
    } else {
        $response = PAGI::Response::Text->new(
            status => 405, headers => [['allow', 'POST']], content => "Use POST to echo a body.\n",
        );
    }
    await $response->call($scope, $receive, $send);
};

with_middleware(
    $app,
    PAGI::Middleware::ErrorHandler->new,
    PAGI::Middleware::BodyLimit->new(max_bytes => 1024 * 1024),
);

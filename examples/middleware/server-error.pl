#!/usr/bin/env perl
# pagi-server --app examples/middleware/server-error.pl --port 5000
#
# origin='Origin: https://app.example.com'
# curl -i -H "$origin" -d hello http://localhost:5000/
# head -c 65537 /dev/zero | curl -i -H "$origin" --data-binary @- http://localhost:5000/
# curl -i -H "$origin" http://localhost:5000/fail
#
# The 200, 413 and 500 each carry an X-Request-ID the browser can read.
# The server logs the deliberate failure. The client gets a generic 500.

use v5.40;
use Future::AsyncAwait;
use PAGI::Exception::HTTP;
use PAGI::Lifespan;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::CORS;
use PAGI::Middleware::GZip;
use PAGI::Middleware::RequestId;
use PAGI::Middleware::ServerError;
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Utils qw(with_middleware);

my $upload = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    die "deliberate failure\n" if $req->method eq 'GET' && $req->path eq '/fail';
    PAGI::Exception::HTTP->throw(status_code => 404)
        unless $req->method eq 'POST' && $req->path eq '/';

    my $bytes = await $req->body;
    await PAGI::Response::JSON->new(content => {bytes => length $bytes})
        ->call($scope, $receive, $send);
};

my $app = with_middleware(
    $upload,
    PAGI::Middleware::CORS->new(
        origins        => ['https://app.example.com'],
        expose_headers => ['X-Request-ID'],
    ),
    PAGI::Middleware::RequestId->new,
    PAGI::Middleware::ServerError->new,
    PAGI::Middleware::GZip->new,
    PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
);

PAGI::Lifespan->wrap($app);

#!/usr/bin/env perl
#   pagi-server --app examples/request/text.pl --port 5000
#   printf 'caf\351' | curl -H 'Content-Type: text/plain; charset=iso-8859-1' --data-binary @- http://localhost:5000/
#   curl -H 'Content-Type: application/vnd.orders+json' -d '{"order":42}' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Exception::HTTP;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Utils qw(with_middleware);

my $app = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    PAGI::Exception::HTTP->throw(status_code => 405, headers => [['allow', 'POST']])
        unless $req->method eq 'POST';
    my $content;
    if ($req->is_json) {
        $content = await $req->json;
    } elsif (($req->headers->content_type // '') eq 'text/plain') {
        $content = {text => await $req->text(strict => 1)};
    } else {
        PAGI::Exception::HTTP->throw(status_code => 415);
    }
    await PAGI::Response::JSON->new(content => $content)->call($scope, $receive, $send);
};

with_middleware(
    $app,
    PAGI::Middleware::ErrorHandler->new,
    PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
);

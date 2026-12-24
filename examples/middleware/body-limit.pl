#!/usr/bin/env perl
# pagi-server --app examples/middleware/body-limit.pl --port 5000
#
# printf 'hello\n' | curl -i --data-binary @- http://localhost:5000/
# head -c 65537 /dev/zero | curl -i --data-binary @- http://localhost:5000/
# head -c 65537 /dev/zero | curl --http1.1 -i -T - -X POST -H 'Expect:' http://localhost:5000/
#
# The first POST returns 200 and {"bytes":6}. The second declares its length
# and the third streams the same data. Both return 413 with the message
# "Request body exceeds 65536 bytes."

use v5.40;
use Future::AsyncAwait;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Utils qw(with_middleware);

my $app = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $body = await $req->body;
    await PAGI::Response::JSON->new(
        content => { bytes => length $body },
    )->call($scope, $receive, $send);
};

with_middleware(
    $app,
    PAGI::Middleware::ErrorHandler->new,
    PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
);

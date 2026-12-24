#!/usr/bin/env perl
# pagi-server --app examples/middleware/cors.pl --port 5000
#
# origin='Origin: https://app.example.com'
# curl -i -X OPTIONS -H "$origin" -H 'Access-Control-Request-Method: POST' http://localhost:5000/
# curl -i -H "$origin" -d hello http://localhost:5000/
# head -c 65537 /dev/zero | curl -i -H "$origin" --data-binary @- http://localhost:5000/
#
# Check Access-Control-Allow-Origin on the 204, 200 and 413. Try another
# origin and the header disappears. curl can still read the response.

use v5.40;
use PAGI::Lifespan;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::CORS;
use PAGI::Middleware::ErrorHandler;
use PAGI::Response::Text;
use PAGI::Utils qw(with_middleware);

# The last POST declares its size in Content-Length. BodyLimit rejects it
# before the app runs. The 413 from ErrorHandler goes back through CORS.
my $app = with_middleware(
    PAGI::Response::Text->new(content => "OK\n"),
    PAGI::Middleware::CORS->new(origins => ['https://app.example.com']),
    PAGI::Middleware::ErrorHandler->new,
    PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
);

PAGI::Lifespan->wrap($app);

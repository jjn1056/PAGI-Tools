#!/usr/bin/env perl
# pagi-server --app examples/middleware/conditional-get.pl --port 5000
# curl -i http://localhost:5000/
# curl -i -H 'If-None-Match: "menu-7"' http://localhost:5000/
# curl -i -H 'If-None-Match: "menu-6"' http://localhost:5000/
#
# The first GET returns the menu and its ETag. Send that tag back to get
# a 304 with no body. An older tag gets the current menu again.
# The middleware still calls the app for all three requests. To skip
# loading the menu on the second request, see examples/request/conditional-get.pl.

use v5.40;
use PAGI::Lifespan;
use PAGI::Middleware::ConditionalGet;
use PAGI::Response::Text;

my $menu = PAGI::Response::Text->new(
    content => "Today's soup is tomato.\n",
    headers => [etag => '"menu-7"', 'cache-control' => 'no-cache'],
);

PAGI::Lifespan->wrap(PAGI::Middleware::ConditionalGet->new->wrap($menu));

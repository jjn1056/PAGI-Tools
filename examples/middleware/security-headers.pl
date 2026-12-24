#!/usr/bin/env perl
# pagi-server --app examples/middleware/security-headers.pl --port 5000
# curl -i http://localhost:5000/
# curl -i http://localhost:5000/widget
#
# The home page gets X-Frame-Options: DENY from the middleware. The widget
# keeps its own SAMEORIGIN so the home page can embed it.

use v5.40;
use PAGI::App::URLMap;
use PAGI::Lifespan;
use PAGI::Middleware::SecurityHeaders;
use PAGI::Response::HTML;

my $pages = PAGI::App::URLMap->new;
$pages->mount('/' => PAGI::Response::HTML->new(
    content => '<h1>Dashboard</h1><iframe src="/widget" title="Status"></iframe>',
));
$pages->mount('/widget' => PAGI::Response::HTML->new(
    content => '<p>All systems online</p>',
    headers => ['x-frame-options' => 'SAMEORIGIN'],
));

my $app = PAGI::Middleware::SecurityHeaders->new(
    x_frame_options         => 'DENY',
    content_security_policy => "default-src 'self'",
)->wrap($pages);

PAGI::Lifespan->wrap($app);

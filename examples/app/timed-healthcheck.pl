#!/usr/bin/env perl
# Serve a liveness probe. The JSON body reports health and x-runtime
# gives the seconds that elapsed before the response started.
#
#   pagi-server --app examples/app/timed-healthcheck.pl --port 5000
#   curl -i http://localhost:5000/

use v5.40;
use PAGI::App::Healthcheck;
use PAGI::Middleware::Runtime;

my $health = PAGI::App::Healthcheck->new(version => '1.0');
PAGI::Middleware::Runtime->new->wrap($health);

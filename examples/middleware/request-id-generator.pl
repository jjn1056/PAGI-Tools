#!/usr/bin/env perl
# Run this app and make two requests to see the worker PID and its counter
# in x-request-id. Workers forked from the same parent repeat the counts.
#
#   pagi-server --app examples/middleware/request-id-generator.pl --port 5000
#   curl -i http://localhost:5000/

use v5.40;
use PAGI::Middleware::RequestId;
use PAGI::Response::Text;

my $app = PAGI::Response::Text->new(content => "OK\n");
my $counter = 0;
PAGI::Middleware::RequestId->new(
    generator => sub ($scope) { sprintf 'orders-%d-%d', $$, ++$counter },
)->wrap($app);

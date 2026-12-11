#!/usr/bin/env perl
#   pagi-server --app examples/middleware/access-log.pl --port 5000
#   curl 'http://localhost:5000/orders?view=short'
# The common log line includes the client's address and the HTTP version.

use v5.40;
use PAGI::Middleware::AccessLog;
use PAGI::Response::Text;

my $app = PAGI::Middleware::AccessLog->new(
    format => 'common',
    logger => sub ($line) { warn "access: $line" },
)->wrap(PAGI::Response::Text->new(content => "ok\n"));

$app;

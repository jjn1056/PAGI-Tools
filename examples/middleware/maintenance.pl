#!/usr/bin/env perl
# pagi-server --app examples/middleware/maintenance.pl --port 5000
# curl -i http://localhost:5000/         # 200
# touch examples/middleware/maintenance.flag
# curl -i http://localhost:5000/         # 503 with Retry-After: 60
# curl -i http://localhost:5000/health   # 200
# rm examples/middleware/maintenance.flag
# curl -i http://localhost:5000/         # 200 again, same server
#
# If PAGI_HOME is set, create the flag in that directory instead.

use v5.40;
use PAGI::App::Healthcheck;
use PAGI::App::URLMap;
use PAGI::Lifespan;
use PAGI::Middleware::Maintenance;
use PAGI::Response::Text;
use PAGI::Utils qw(app_home);

my $shop = PAGI::App::URLMap->new(
    default => PAGI::Response::Text->new(content => "Shop open\n"),
);
$shop->mount('/health' => PAGI::App::Healthcheck->new);

my $flag = app_home(__FILE__, 'maintenance.flag');
my $app = PAGI::Middleware::Maintenance->new(
    enabled      => sub { -e $flag },
    bypass_paths => ['/health'],
    retry_after  => 60,
)->wrap($shop);

PAGI::Lifespan->wrap($app);

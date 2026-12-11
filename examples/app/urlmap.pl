#!/usr/bin/env perl
#   pagi-server --app examples/app/urlmap.pl --port 5000
#   curl http://localhost:5000/health
#   curl 'http://localhost:5000/api/orders/a%2Fb?view=short'

use v5.40;
use File::Basename qw(dirname);
use File::Spec;
use PAGI::App::Healthcheck;
use PAGI::App::URLMap;
use PAGI::Middleware::AccessLog;

my $file = File::Spec->rel2abs(dirname(__FILE__) . '/connection-paths.pl');
my $paths = do $file or die $@ || $!;
my $map = PAGI::App::URLMap->new;
$map->mount('/health' => PAGI::App::Healthcheck->new);
$map->mount('/api' => $paths);
my $app = PAGI::Middleware::AccessLog->new(format => 'tiny')->wrap($map);

$app;

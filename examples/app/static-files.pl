#!/usr/bin/env perl
# pagi-server -Ilib --app examples/app/static-files.pl --port 5000
# curl -i http://localhost:5000/assets/
# curl -I http://localhost:5000/assets/site.css
use v5.40;
use File::Spec;
use PAGI::App::File;
use PAGI::App::URLMap;
use PAGI::Utils qw(app_home);

my $assets = File::Spec->catdir(app_home(__FILE__), 'assets');
my $map = PAGI::App::URLMap->new;
$map->mount('/assets' => PAGI::App::File->new(root => $assets));
$map->to_app;

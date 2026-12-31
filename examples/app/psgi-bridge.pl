#!/usr/bin/env perl
#   pagi-server -Ilib --app examples/app/psgi-bridge.pl --port 5000 --workers 1
#   curl http://localhost:5000/legacy/orders
#   curl --data-binary 'hello' http://localhost:5000/legacy
use v5.40;
use PAGI::App::Healthcheck;
use PAGI::App::URLMap;
use PAGI::App::WrapPSGI;
use PAGI::Middleware::TrustedHosts;

# Replace this coderef with your application's PSGI entry point.
my $legacy = sub ($env) {
    if ($env->{REQUEST_METHOD} eq 'POST') {
        local $/;
        my $bytes = readline($env->{'psgi.input'}) // '';
        return [200, ['Content-Type' => 'application/octet-stream'], [$bytes]];
    }
    return [200, ['Content-Type' => 'text/plain'],
        ["$env->{SCRIPT_NAME}\n", "$env->{PATH_INFO}\n"]];
};

my $map = PAGI::App::URLMap->new;
$map->mount('/health' => PAGI::App::Healthcheck->new);
$map->mount('/legacy' => PAGI::App::WrapPSGI->new(psgi_app => $legacy));

PAGI::Middleware::TrustedHosts->new(
    hosts => ['localhost:5000', '127.0.0.1:5000'],
)->wrap($map);

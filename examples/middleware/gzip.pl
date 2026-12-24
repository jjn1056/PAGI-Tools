#!/usr/bin/env perl
# pagi-server --app examples/middleware/gzip.pl --port 5000
# curl -i --compressed http://localhost:5000/
# curl -i --compressed http://localhost:5000/stream
# curl -i -H 'Accept-Encoding: gzip;q=0' http://localhost:5000/
#
# curl decodes the same report both ways. Only the buffered gzip response
# has a Content-Length. The last request gets the uncompressed report.

use v5.40;
use Future::AsyncAwait;
use PAGI::App::URLMap;
use PAGI::Lifespan;
use PAGI::Middleware::GZip;
use PAGI::Response::Stream;
use PAGI::Response::Text;

sub batch ($first) {
    return join '', map { "Order $_ shipped\n" } $first .. $first + 24;
}

my $reports = PAGI::App::URLMap->new;
$reports->mount('/' => PAGI::Response::Text->new(
    content => join('', map { batch($_) } 1, 26, 51, 76),
));
$reports->mount('/stream' => PAGI::Response::Stream->new(
    content_type => 'text/plain; charset=utf-8',
    body => async sub ($writer) {
        for my $first (1, 26, 51, 76) {
            await $writer->write_text(batch($first));
        }
    },
));

PAGI::Lifespan->wrap(PAGI::Middleware::GZip->new->wrap($reports));

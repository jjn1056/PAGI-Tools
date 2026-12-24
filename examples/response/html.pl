#!/usr/bin/env perl
# PAGI::Response::HTML sends your markup as UTF-8. Escape the visitor's
# name before putting it in the page title and greeting.
#
#   cpanm HTML::Escape
#   pagi-server --app examples/response/html.pl --port 5000
#   curl -i http://localhost:5000/
#   curl -i 'http://localhost:5000/hello?name=Zo%C3%AB+%26+Ada'
#   curl -i 'http://localhost:5000/hello?name=%3Cscript%3E'     # sent as &lt;script&gt;

use v5.40;
use utf8;
use Future::AsyncAwait;
use HTML::Escape qw(escape_html);
use PAGI::HTTPConnection;
use PAGI::Response::HTML;

sub page ($title, $body) {
    return PAGI::Response::HTML->new(content => <<~HTML);
        <!doctype html>
        <html><head><meta charset="utf-8"><title>$title</title></head>
        <body>$body</body></html>
        HTML
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';

    my $response;
    if ($scope->{path} eq '/') {
        $response = page('Hello', '<p>Grüße 🌍 — try <a href="/hello?name=Ada">/hello?name=Ada</a></p>');
    }
    elsif ($scope->{path} eq '/hello') {
        my $conn = PAGI::HTTPConnection->new(scope => $scope);
        my $name = escape_html($conn->query_param('name') // 'stranger');
        $response = page("Hello, $name", "<p>Hello, $name!</p>");
    }
    else {
        $response = PAGI::Response::HTML->new(status => 404, content => "<p>Not Found</p>\n");
    }

    await $response->call($scope, $receive, $send);
};

$app;

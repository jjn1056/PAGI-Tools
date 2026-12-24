#!/usr/bin/env perl
# PAGI::Response::Redirect sets the status and Location. Escape individual
# query values before putting them in the URL.
#
#   pagi-server --app examples/response/redirect.pl --port 5000
#   curl -i http://localhost:5000/old                     # 308 Permanent Redirect to /new
#   curl -i -X POST 'http://localhost:5000/search?q=caf%C3%A9+%26+tea'   # 303 to /results?q=caf%C3%A9%20%26%20tea
#   curl -i -X POST http://localhost:5000/login          # 303 to /, with a session cookie
#   curl -iL http://localhost:5000/old                    # follow it to /new

use v5.40;
use Future::AsyncAwait;
use URI::Escape qw(uri_escape_utf8);
use PAGI::HTTPConnection;
use PAGI::Response::Redirect;
use PAGI::Response::Text;

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my ($method, $path) = @$scope{qw(method path)};

    my $response;
    if ($path eq '/old') {
        # Moved for good, and the method kept: 308.
        $response = PAGI::Response::Redirect->new(url => '/new', status => 308);
    }
    elsif ($path eq '/search' && $method eq 'POST') {
        # The browser follows a 303 with a GET. Keep & and # inside the search term.
        my $conn = PAGI::HTTPConnection->new(scope => $scope);
        my $q = uri_escape_utf8($conn->query_param('q') // '');
        $response = PAGI::Response::Redirect->new(url => "/results?q=$q", status => 303);
    }
    elsif ($path eq '/login' && $method eq 'POST') {
        $response = PAGI::Response::Redirect->new(url => '/', status => 303)
            ->set_cookie(session => 'abc123', httponly => 1, samesite => 'lax');
    }
    elsif ($path eq '/new' || $path eq '/' || $path eq '/results') {
        $response = PAGI::Response::Text->new(content => "You are at $path\n");
    }
    else {
        $response = PAGI::Response::Text->new(status => 404, content => "Not Found\n");
    }

    await $response->call($scope, $receive, $send);
};

$app;

#!/usr/bin/env perl
# Read both spellings of a cookie while clients migrate to the new name.
#
#   pagi-server --app examples/app/connection-subclass.pl --port 5000
#   curl -b 'colour=blue' http://localhost:5000/
#   curl -b 'colour=blue; color=red' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Response;

package MyApp::Connection {
    use parent 'PAGI::HTTPConnection';

    sub prepare_cookies ($self, $headers) {
        my $cookies = $self->SUPER::prepare_cookies($headers);
        $cookies->{color} //= $cookies->{colour} if exists $cookies->{colour};
        return $cookies;
    }
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $conn = MyApp::Connection->new(scope => $scope);
    my $color = $conn->cookie('color') // 'default';
    await PAGI::Response->new(content_type => 'application/octet-stream', content => "$color\n")
        ->call($scope, $receive, $send);
};

$app;

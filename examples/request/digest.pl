#!/usr/bin/env perl
#   pagi-server --app examples/request/digest.pl --port 5000
#   curl --data-binary @README.md http://localhost:5000/

use v5.40;
use Digest::SHA ();
use Future::AsyncAwait;
use PAGI::Request;
use PAGI::Response::Text;

my $app = async sub ($scope, $receive, $send) {
    my $request = PAGI::Request->new(scope => $scope, receive => $receive);
    my $digest = Digest::SHA->new(256);
    my $stream = $request->body_stream;
    try {
        while (defined(my $chunk = await $stream->next_chunk)) {
            $digest->add($chunk);
        }
    } catch ($error) {
        die $error unless $error isa PAGI::Exception::ClientDisconnect;
        warn "Upload interrupted: " . $error->reason . "\n";
        return;
    }
    await PAGI::Response::Text->new(content => $digest->hexdigest)->call($scope, $receive, $send);
};
$app;

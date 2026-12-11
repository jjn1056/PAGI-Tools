#!/usr/bin/env perl
#   pagi-server --app examples/request/multipart-stream.pl --port 5000
#   curl -H 'Content-Type: text/csv' --data-binary @orders.csv http://localhost:5000/
#   curl -d 'doc=hello' http://localhost:5000/
#   curl -F title=Hello -F doc=@README.md http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use Digest::SHA ();
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Middleware::ErrorHandler;

my $app = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $digest = Digest::SHA->new(256);
    my $size = 0;
    my $add_stream = async sub ($reader) {
        while (defined(my $bytes = await $reader->next_chunk)) {
            $digest->add($bytes);
            $size += length $bytes;
        }
    };

    if ($req->is_multipart) {
        my $parts = $req->multipart_stream(max_parts => 2);
        while (defined(my $part = await $parts->next)) {
            next unless $part->is_file && ($part->name // '') eq 'doc';
            await $add_stream->($part);
        }
    } elsif ($req->is_form) {
        my $bytes = await $req->form_param('doc', raw => 1) // '';
        $digest->add($bytes);
        $size = length $bytes;
    } else {
        await $add_stream->($req->body_stream);
    }
    await PAGI::Response::JSON->new(content => {
        bytes => $size, sha256 => $digest->hexdigest,
    })->call($scope, $receive, $send);
};

PAGI::Middleware::ErrorHandler->new->wrap($app);

#!/usr/bin/env perl
# pagi-server --app examples/request/multipart-parts.pl --port 5000
# curl -F title=Notes -F doc=@README.md http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use Digest::SHA ();
use Encode ();
use PAGI::Exception::HTTP ();
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;

async sub summarize ($req) {
    my $parts = $req->multipart_stream(max_parts => 8);
    my ($title, @documents);

    while (my $part = await $parts->next) {
        my $name = $part->name // '';
        if ($name eq 'title' && !$part->is_file) {
            my $bytes = '';
            while (defined(my $chunk = await $part->next_chunk)) {
                PAGI::Exception::HTTP->throw(status_code => 413, client_message => 'Title exceeds 256 bytes')
                    if $part->size > 256;
                $bytes .= $chunk;
            }
            $title = Encode::decode('UTF-8', $bytes);
        } elsif ($name eq 'doc' && $part->is_file) {
            my $digest = Digest::SHA->new(256);
            while (defined(my $chunk = await $part->next_chunk)) {
                $digest->add($chunk);
            }
            push @documents, { bytes => $part->size, sha256 => $digest->hexdigest };
        }
    }
    return { title => $title, documents => \@documents };
}

my $app = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $summary = await summarize($req);
    await PAGI::Response::JSON->new(content => $summary)->call($scope, $receive, $send);
};

PAGI::Middleware::ErrorHandler->new->wrap($app);

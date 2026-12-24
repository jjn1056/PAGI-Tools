#!/usr/bin/env perl
#   PAGI_UPLOAD_DIR=/path/to/uploads pagi-server --app examples/request/body-handle.pl --port 5000
#   curl --data-binary @README.md http://localhost:5000/
use v5.40;
use Future::AsyncAwait;
use Digest::SHA ();
use File::Basename qw(basename);
use File::Copy qw(copy);
use File::Spec ();
use File::Temp ();
use PAGI::Exception::HTTP ();
use PAGI::Middleware::ErrorHandler;
use PAGI::Middleware::BodyLimit;
use PAGI::Response::JSON;
use PAGI::Utils qw(with_middleware);

package Upload::Request {
    use parent 'PAGI::Request';

    # Request writes to this regular file synchronously.
    async sub store_body ($self, $reader, $part) {
        my $fh = File::Temp->new;
        binmode($fh, ':raw') or die "binmode upload: $!";
        while (defined(my $chunk = await $reader->next_chunk)) {
            local $\;
            print {$fh} $chunk or die "write upload: $!";
        }
        seek($fh, 0, 0) or die "rewind upload: $!";
        return $fh;
    }
}

my $directory = $ENV{PAGI_UPLOAD_DIR} // File::Spec->tmpdir;
my $app = async sub ($scope, $receive, $send) {
    my $req = Upload::Request->new(scope => $scope, receive => $receive);
    PAGI::Exception::HTTP->throw(status_code => 405, headers => [['allow', 'POST']])
        unless $req->method eq 'POST';

    my $source = await $req->body_handle;
    # Hashing the completed file and copying it below both run synchronously.
    my $sha = Digest::SHA->new(256)->addfile($source)->hexdigest;
    seek($source, 0, 0) or die "rewind upload: $!";

    my $saved = File::Temp->new('upload-XXXXXXXX', DIR => $directory);
    binmode $saved, ':raw' or die "binmode upload destination: $!";
    copy($source, $saved) or die "copy upload: $!";
    close $saved or die "close upload destination: $!";
    $saved->unlink_on_destroy(0);  # keep only a successfully copied upload
    await PAGI::Response::JSON->new(
        status => 201, content => { id => basename($saved->filename), sha256 => $sha },
    )->call($scope, $receive, $send);
};

with_middleware(
    $app,
    PAGI::Middleware::ErrorHandler->new,
    PAGI::Middleware::BodyLimit->new(max_bytes => 16 * 1024 * 1024),
);

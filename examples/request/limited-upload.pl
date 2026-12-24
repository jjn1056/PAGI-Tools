#!/usr/bin/env perl
# mkdir -p uploads
# PAGI_UPLOAD_DIR=uploads pagi-server --app examples/request/limited-upload.pl --port 5000
#
# printf 'hello\n' | curl -i --data-binary @- http://localhost:5000/
# head -c 65537 /dev/zero | curl -i --data-binary @- http://localhost:5000/
# head -c 65537 /dev/zero | curl --http1.1 -i -T - -X POST -H 'Expect:' http://localhost:5000/
#
# The 201 gives the saved filename. Both 413s leave the directory as it was.
# The second POST declares its length. The third streams with chunked framing.

use v5.40;
use Future::AsyncAwait;
use File::Temp ();
use File::Basename qw(basename);
use File::Spec ();
use PAGI::Exception::HTTP;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Utils qw(with_middleware);

my $directory = $ENV{PAGI_UPLOAD_DIR} // File::Spec->tmpdir;
my $upload = async sub ($scope, $receive, $send) {
    PAGI::Exception::HTTP->throw(status_code => 405, headers => [['allow', 'POST']])
        unless ($scope->{method} // '') eq 'POST';
    my $stream = PAGI::Request->new(scope => $scope, receive => $receive)->body_stream;
    # Local file operations are synchronous. File::Temp owns the partial file.
    my $file = File::Temp->new('upload-XXXXXXXX', DIR => $directory, SUFFIX => '.part');
    my $destination = $file->filename =~ s/\.part\z//r;
    try {
        binmode($file, ':raw') or die "binmode upload: $!";
        while (defined(my $bytes = await $stream->next_chunk)) {
            local $\;
            print {$file} $bytes or die "write upload: $!";
        }
        close $file or die "close upload: $!";
        # Publish the finished file atomically, preserving any existing destination.
        link($file->filename, $destination) or die "publish upload: $!";
    } catch ($error) {
        undef $file;  # remove partial work before the error handler runs
        die $error;
    }
    undef $file;
    await PAGI::Response::JSON->new(status => 201, content => {id => basename($destination)})
        ->call($scope, $receive, $send);
};

my $renderer = sub ($error, $scope) {
    return unless $error isa PAGI::Exception::RequestBody
        && $error->reason eq 'too_large';

    return PAGI::Response::JSON->new(
        status  => 413,
        content => { error => 'upload_too_large' },
    );
};

with_middleware(
    $upload,
    PAGI::Middleware::ErrorHandler->new(renderer => $renderer),
    PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
);

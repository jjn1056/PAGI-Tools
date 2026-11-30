use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use File::Spec;
use IO::File;
use Scalar::Util ();
use PAGI::Test::Client;
use Test::Lib;
use Test::TempDir::Tiny qw(tempdir);
use PAGITest::LowercaseHeaders;

use PAGI::Response::Filehandle;

my $dir  = tempdir();
my $path = File::Spec->catfile($dir, 'cafe.txt');
{
    open my $out, '>:raw', $path or die "can't write $path: $!";
    print {$out} "caf\xc3\xa9\n";    # 6 bytes
    close $out;
}

sub disk_fh {
    open my $fh, '<:raw', $path or die "can't read $path: $!";
    return $fh;
}

# Serves a response for one GET, as a strict server would.
sub get { PAGI::Test::Client->new(app => $_[0])->get('/') }

subtest 'a handle on a disk file: its bytes, and its size' => sub {
    my $res = get(PAGI::Response::Filehandle->new(fh => disk_fh()));
    is $res->status, 200, 'status 200';
    is $res->content, "caf\xc3\xa9\n", 'the bytes, as they are';
    is $res->header('content-type'), 'application/octet-stream', 'octet-stream unless you give a type';
    is $res->header('content-length'), 6, "the file's size";
};

subtest 'an IO::Handle object is a handle too' => sub {
    my $fh = IO::File->new($path, '<') or die "can't read $path: $!";
    binmode $fh;
    is get(PAGI::Response::Filehandle->new(fh => $fh))->content, "caf\xc3\xa9\n", 'the same bytes';
};

subtest 'a type you give, and a slice' => sub {
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), content_type => 'text/plain; charset=utf-8'))
        ->header('content-type'), 'text/plain; charset=utf-8', 'the type, as given';
    my $res = get(PAGI::Response::Filehandle->new(fh => disk_fh(), offset => 3, length => 2));
    is [$res->content, $res->header('content-length')], ["\xc3\xa9", 2], 'offset and length: that slice';
    $res = get(PAGI::Response::Filehandle->new(fh => disk_fh(), offset => 3));
    is [$res->content, $res->header('content-length')], ["\xc3\xa9\n", 3], 'offset alone: the rest of the file';
    $res = get(PAGI::Response::Filehandle->new(fh => disk_fh(), offset => 100));
    is [$res->content, $res->header('content-length')], ['', 0], 'an offset past the end: nothing, and 0';
};

subtest 'a handle part-way through: from where it is, and its size from there' => sub {
    my $fh = disk_fh();
    read $fh, my $skipped, 2;
    my $res = get(PAGI::Response::Filehandle->new(fh => $fh));
    is [$res->content, $res->header('content-length')], ["f\xc3\xa9\n", 4], 'the rest, and the size of the rest';
};

subtest 'the size declared is the size sent, even if the file changes after new' => sub {
    my $grow = File::Spec->catfile($dir, 'grow.txt');
    open my $out, '>:raw', $grow or die $!;
    print {$out} 'abcdef';
    close $out;
    open my $fh, '<:raw', $grow or die $!;
    my $response = PAGI::Response::Filehandle->new(fh => $fh);
    open $out, '>>:raw', $grow or die $!;
    print {$out} 'GHIJ';
    close $out;
    my $res = get($response);
    is [$res->content, $res->header('content-length')], ['abcdef', 6], 'the 6 bytes declared, not the 10 there now';
};

subtest 'a length past the end of a file: what is there' => sub {
    my $res = get(PAGI::Response::Filehandle->new(fh => disk_fh(), length => 100));
    is [$res->content, $res->header('content-length')], ["caf\xc3\xa9\n", 6], 'capped at the file';
    $res = get(PAGI::Response::Filehandle->new(fh => disk_fh(), offset => 4, length => 100));
    is [$res->content, $res->header('content-length')], ["\xa9\n", 2], 'and from an offset';
};

# The Content-Length a response declares, from its headers.
sub declared_length {
    my ($response) = @_;
    my ($length) = map { $_->[1] } grep { $_->[0] eq q{content-length} } @{ $response->headers };
    return $length;
}

# The body event the response sends, captured: the one after the start.
sub body_event {
    my ($response) = @_;
    my @events;
    $response->call({ type => q{http}, method => q{GET} }, sub { Future->new }, sub { push @events, shift; Future->done })->get;
    return $events[1];
}

package Local::TiedReader {
    sub TIEHANDLE { bless { data => $_[1] }, $_[0] }
    sub READ { my $self = shift; my $n = length $self->{data}; $_[0] = $self->{data}; $self->{data} = ''; $n }
    sub EOF  { 1 }
}

subtest 'a handle with no position to trust: neither offset nor length is sent for it' => sub {
    open my $pipe, '-|', $^X, '-e', 'print "head\nrest"' or die "no pipe: $!";
    my $header = <$pipe>;
    my $response;
    ok lives { $response = PAGI::Response::Filehandle->new(fh => $pipe) }, 'a pipe read past a line';
    my $event = body_event($response);
    ok !exists $event->{offset} && !exists $event->{length}, 'no offset or length: the server reads on from where it is';
    is declared_length($response), undef, 'and no size';
    close $pipe;

    local *TIED;
    tie *TIED, 'Local::TiedReader', 'tied bytes';
    ok no_warnings { $response = PAGI::Response::Filehandle->new(fh => \*TIED) }, 'a tied handle with no TELL: no warning';
    $event = body_event($response);
    ok !exists $event->{offset} && !exists $event->{length}, 'and no offset or length';
};

subtest 'offset and length go out as numbers' => sub {
    my $response = PAGI::Response::Filehandle->new(fh => disk_fh(), offset => '002', length => '003');
    is declared_length($response), '3', 'a Content-Length of 3, not 003';
    is [@{ body_event($response) }{qw(offset length)}], [2, 3], 'and the event says 2 and 3';
};

subtest 'an in-memory handle: its bytes, and no Content-Length' => sub {
    my $bytes = "name,city\nZo\xc3\xab,Z\xc3\xbcrich\n";
    open my $fh, '<', \$bytes or die $!;
    my $res = get(PAGI::Response::Filehandle->new(fh => $fh));
    is $res->content, $bytes, 'the bytes';
    is $res->header('content-length'), undef, 'no size to give';
};

subtest 'the handle is yours: open after call, and closing it then is safe' => sub {
    my $fh = disk_fh();
    get(PAGI::Response::Filehandle->new(fh => $fh));
    ok defined Scalar::Util::openhandle($fh), 'still open';

    my $closed;
    my $app = async sub {
        my ($scope, $receive, $send) = @_;
        my $handle = disk_fh();
        await PAGI::Response::Filehandle->new(fh => $handle)->call($scope, $receive, $send);
        close $handle;
        $closed = 1;
    };
    is get($app)->content, "caf\xc3\xa9\n", 'closed right after call: all of it was sent';
    ok $closed, 'and it was closed';
};

subtest 'filename and inline: a Content-Disposition, as File sends it' => sub {
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => 'report.csv'))->header('content-disposition'),
        'attachment; filename="report.csv"', 'filename: an attachment';
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => 'report.csv', inline => 1))
        ->header('content-disposition'), 'inline; filename="report.csv"', 'inline';
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => "r\x{e9}sum\x{e9}.pdf"))
        ->header('content-disposition'), q{attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf}, 'a non-ASCII filename';
    my $res = get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => 'report.csv',
        headers => [['Content-Disposition', 'attachment; filename="mine.csv"']]));
    is [map { $_->[1] } grep { $_->[0] eq 'content-disposition' } @{ $res->header_pairs }],
        ['attachment; filename="mine.csv"'], 'one in headers wins, and is the only one';
    is get(PAGI::Response::Filehandle->new(fh => disk_fh()))->header('content-disposition'), undef, 'none by default';
};

subtest 'filename names the type, as File\'s does' => sub {
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => 'export.zip'))->header('content-type'),
        'application/zip', 'from its extension';
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => 'export.zip', content_type => 'text/plain'))
        ->header('content-type'), 'text/plain', 'a type you give wins';
    is get(PAGI::Response::Filehandle->new(fh => disk_fh(), filename => 'export.xyz'))->header('content-type'),
        'application/octet-stream', 'an extension no one knows: octet-stream';
};

subtest 'what new refuses, at your line' => sub {
    my $at = qr/ at \Q${\ __FILE__}\E line/;
    like dies { PAGI::Response::Filehandle->new }, qr/\Afh is required: an open filehandle to send$at/, 'no fh';
    my $closed = disk_fh();
    close $closed;
    like dies { PAGI::Response::Filehandle->new(fh => $closed) }, qr/\Afh must be an open filehandle$at/, 'a closed one';
    like dies { PAGI::Response::Filehandle->new(fh => $path) }, qr/\Afh must be an open filehandle$at/, 'a path, not a handle';
    like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), content => 'x') },
        qr/\Aa filehandle response has no content: give fh, not content$at/, 'content';
    for my $status (101, 204, 205, 304) {
        like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), status => $status) },
            qr/\Astatus $status has no body to send: .+$at/, "status $status";
    }
    like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), filename => "a\nb") },
        qr/\Afilename contains a control character$at/, 'a filename with a control character';
    like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), filename => []) },
        qr/\Afilename must be a string, not a reference$at/, 'a filename reference';
    like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), filename => bless({}, 'Local::Named')) },
        qr/\Afilename must be a string, not a reference$at/, 'an object: a filename is a string';
    for my $bad (-2, 'x', 1.5, '', "5\n") {
        like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), offset => $bad) },
            qr/\Aoffset must be a whole number of bytes, 0 or more$at/, "offset '$bad'";
        like dies { PAGI::Response::Filehandle->new(fh => disk_fh(), length => $bad) },
            qr/\Alength must be a whole number of bytes, 0 or more$at/, "length '$bad'";
    }
};

subtest 'a Content-Length you give is the one sent' => sub {
    open my $pipe, '-|', $^X, '-e', 'print "piped"' or die "no pipe: $!";
    my $response = PAGI::Response::Filehandle->new(fh => $pipe, headers => [['Content-Length', 5]]);
    is [map { $_->[1] } grep { $_->[0] eq 'content-length' } @{ $response->headers }], [5],
        'yours, for a handle with no size of its own';
    $response = PAGI::Response::Filehandle->new(fh => disk_fh(), headers => [['Content-Length', 6]]);
    is [map { $_->[1] } grep { $_->[0] eq 'content-length' } @{ $response->headers }], [6], 'and the only one';
    close $pipe;
};

subtest 'set_cookie, as on any response' => sub {
    my $response = PAGI::Response::Filehandle->new(fh => disk_fh());
    $response->set_cookie(session => 'abc');
    like get($response)->header('set-cookie'), qr/\Asession=abc;/, 'the cookie';
};

done_testing;

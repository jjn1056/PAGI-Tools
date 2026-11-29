package PAGI::Response::File;

use v5.24;
use warnings;
use parent 'PAGI::Response';
use Carp ();
use Digest::MD5 ();
use File::Spec;
use Future::AsyncAwait;
use PAGI::Utils ();

# The configuration, checked here, once; the file itself is looked at per
# request, in call, so a file replaced on disk is served as it is now.
sub prepare {
    my ($self, $args) = @_;
    my $path = PAGI::Utils::stringified($args->{path}, 'path');
    Carp::croak('path is required: the absolute path of the file to send')
        unless defined $path && length $path;
    Carp::croak('path contains a NUL byte') if $path =~ /\0/;
    Carp::croak("path must be absolute: the server opens it, not your working directory (use File::Spec->rel2abs)")
        unless File::Spec->file_name_is_absolute($path);
    my $filename = $args->{filename};
    Carp::croak('filename must be a string, not a reference') if ref $filename;
    Carp::croak('filename contains a control character')
        if defined $filename && $filename =~ /[\x00-\x1F\x7F]/;
    $self->{path}     = $path;
    $self->{filename} = $filename;
    $self->{etag}     = $args->{etag}   // 1;
    $self->{ranges}   = $args->{ranges} // 1;
    $self->SUPER::prepare($args);
    # Yours is the one sent, if you gave one, as for Content-Type.
    my $has_disposition = grep { $_->[0] eq 'content-disposition' } @{ $self->{headers} };
    push @{ $self->{headers} }, ['content-disposition', PAGI::Utils::content_disposition($args->{inline} ? 'inline' : 'attachment', $filename)]
        if !$has_disposition && (defined $filename || $args->{inline});
    return;
}

# The status: yours, else 200. File always sends the file, so not a status
# with no body, and not 206, which it sends itself for a Range request.
sub prepare_status {
    my ($self, $args) = @_;
    my $status = $self->SUPER::prepare_status($args);
    Carp::croak("status 206 is File's to send, for a Range request") if $status eq '206';
    Carp::croak("status $status has no body: File always sends one")
        if $status =~ /\A1\d\d\z/ || $status eq '204' || $status eq '205' || $status eq '304';
    return $status;
}

# No body to buffer: the server reads the file when the response is sent.
sub prepare_body { return undef }

# The type you gave, else the one the filename's extension names, else the
# path's; else application/octet-stream. No charset is added: File sends
# bytes it hasn't read.
sub prepare_content_type {
    my ($self, $args, %prepared) = @_;
    return $args->{content_type} if exists $args->{content_type};
    return PAGI::Utils::media_type_for($self->{filename}) // PAGI::Utils::media_type_for($self->{path})
        // 'application/octet-stream';
}

# Serving the file: looked at now, then the start and one file event.
async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $path = $self->{path};
    my @stat = stat $path or Carp::croak("can't serve $path: $!");
    Carp::croak("can't serve $path: not a regular file") unless -f _;
    Carp::croak("can't serve $path: not readable") unless -r _;
    my $size    = $stat[7];
    my @headers = map { [@$_] } @{ $self->headers };

    # A header you gave is the one sent; File adds only what you didn't, and
    # compares conditional requests against what's sent, yours or its own.
    # Your own Content-Length or Content-Range turns ranges off: File won't
    # send a part under a length or range it didn't make.
    my %given         = map { $_->[0] => $_->[1] } @headers;
    my $etag          = exists $given{etag} ? $given{etag} : $self->{etag} ? _etag(@stat) : undef;
    my $last_modified = $given{'last-modified'} // PAGI::Response::_date($stat[9]);
    my $mtime         = exists $given{'last-modified'} ? _parse_http_date($last_modified) : $stat[9];
    my $ranges        = $self->{ranges} && !exists $given{'content-length'} && !exists $given{'content-range'};
    my @validators    = ((defined $etag && !exists $given{etag} ? ['etag', $etag] : ()),
                         (exists $given{'last-modified'} ? () : ['last-modified', $last_modified]));
    my @accept        = $ranges && !exists $given{'accept-ranges'} ? ['accept-ranges', 'bytes'] : ();
    my @length        = exists $given{'content-length'} ? () : ['content-length', $size];

    if ($self->_not_modified($scope, $etag, $mtime)) {
        await $send->({ type => 'http.response.start', status => 304, headers => [@headers, @validators] });
        await $send->({ type => 'http.response.body', body => '', more => 0 });
        return;
    }

    my @range = $ranges ? $self->_requested_range($scope, $size, $etag, $last_modified) : ();
    if (@range == 1) {    # unsatisfiable
        await $send->({ type => 'http.response.start', status => 416,
            headers => [@headers, ['content-range', "bytes */$size"], ['content-length', 0], @accept, @validators] });
        await $send->({ type => 'http.response.body', body => '', more => 0 });
        return;
    }
    if (@range == 2) {
        my ($first, $last) = @range;
        my $length = $last - $first + 1;
        await $send->({ type => 'http.response.start', status => 206,
            headers => [@headers, ['content-length', $length], ['content-range', "bytes $first-$last/$size"], @accept, @validators] });
        await $send->({ type => 'http.response.body', file => $path, offset => $first, length => $length });
        return;
    }
    await $send->({ type => 'http.response.start', status => $self->status,
        headers => [@headers, @length, @accept, @validators] });
    await $send->({ type => 'http.response.body', file => $path });
    return;
}

# The byte range the request asks for, if File serves it: (first, last)
# for a 206, ('unsatisfiable') for a 416, else () and the whole file. Only
# for a GET of a 200 with ranges on, one bytes= range (RFC 9110 14.2 lets
# a server ignore the rest), and an If-Range naming this file as it is.
sub _requested_range {
    my ($self, $scope, $size, $etag, $last_modified) = @_;
    return () unless $self->{ranges} && $self->status eq '200' && ($scope->{method} // '') eq 'GET';
    my $range = _request_header($scope, 'range');
    return () unless defined $range;
    my $if_range = _request_header($scope, 'if-range');
    return () if defined $if_range && !_same_file($if_range, $etag, $last_modified);
    return _byte_range($range, $size);
}

# Whether the client already has this file, so a 304 does: for a GET or
# HEAD of a 200 (RFC 9110 13.1.3). If-None-Match, when present, decides
# alone: a weak match of any tag it lists, or *, means not modified.
# Otherwise If-Modified-Since: not modified unless the file is newer.
sub _not_modified {
    my ($self, $scope, $etag, $mtime) = @_;
    my $method = $scope->{method} // '';
    return 0 unless $self->status eq '200' && ($method eq 'GET' || $method eq 'HEAD');
    my $if_none_match = _request_header($scope, 'if-none-match');
    if (defined $if_none_match) {
        return 1 if $if_none_match =~ /\A\s*\*\s*\z/;
        return 0 unless defined $etag;
        my $opaque = _opaque_tag($etag);
        return scalar grep { _opaque_tag($_) eq $opaque } split /\s*,\s*/, $if_none_match;
    }
    my $since = _parse_http_date(_request_header($scope, 'if-modified-since'));
    return defined $since && defined $mtime && $mtime <= $since;
}

# An entity-tag without its weakness, for the weak comparison.
sub _opaque_tag {
    my ($tag) = @_;
    $tag =~ s/\A\s*W\///;
    $tag =~ s/\s+\z//;
    return $tag;
}

my %MONTH_NUMBER = (Jan => 0, Feb => 1, Mar => 2, Apr => 3, May => 4, Jun => 5,
                    Jul => 6, Aug => 7, Sep => 8, Oct => 9, Nov => 10, Dec => 11);

# An IMF-fixdate (RFC 9110 5.6.7), "Sun, 06 Nov 1994 08:49:37 GMT", as an
# epoch; undef for anything else.
sub _parse_http_date {
    my ($date) = @_;
    return undef unless defined $date;
    my ($mday, $month, $year, $hour, $min, $sec)
        = $date =~ /\A\s*[A-Z][a-z]{2}, (\d\d) ([A-Z][a-z]{2}) (\d{4}) (\d\d):(\d\d):(\d\d) GMT\s*\z/a
        or return undef;
    return undef unless exists $MONTH_NUMBER{$month};
    require Time::Local;
    return eval { Time::Local::timegm($sec, $min, $hour, $mday, $MONTH_NUMBER{$month}, $year) };
}

# An If-Range names this file: its strong ETag, or its Last-Modified exactly.
sub _same_file {
    my ($if_range, $etag, $last_modified) = @_;
    return defined $etag && $if_range eq $etag if $if_range =~ /\A(?:W\/)?"/;
    return $if_range eq $last_modified;
}

sub _byte_range {
    my ($range, $size) = @_;
    my ($first, $last) = $range =~ /\Abytes=(\d*)-(\d*)\z/a or return ();
    if (!length $first) {    # a suffix: the last N bytes
        return () unless length $last;
        return ('unsatisfiable') if $last == 0;
        return () if $size == 0;    # satisfiable, and it selects all of nothing: the whole file
        return ($last >= $size ? 0 : $size - $last, $size - 1);
    }
    return () if length $last && $last < $first;    # invalid: ignored
    return ('unsatisfiable') if $first >= $size;
    $last = $size - 1 if !length $last || $last >= $size;
    return ($first, $last);
}

# A request header's value, the fields of that name joined with ', ' as
# RFC 9110 5.3 allows; undef if there's none.
sub _request_header {
    my ($scope, $name) = @_;
    my @values = map { $_->[1] } grep { lc $_->[0] eq $name } @{ $scope->{headers} // [] };
    return @values ? join(', ', @values) : undef;
}



# A strong validator for this file as it is: its size and modification
# time, as Starlette's and nginx's are. Nothing from the disk (device,
# inode) or the permissions, so every server behind a load balancer that has
# the same file, with the same time, gives the same ETag.
sub _etag {
    my @stat = @_;
    return '"' . Digest::MD5::md5_hex(join '-', @stat[7, 9]) . '"';
}


1;

=encoding UTF-8

=head1 NAME

PAGI::Response::File - a response that sends a file from disk

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response::File;

    my $app = async sub ($scope, $receive, $send) {
        die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
        my $response = PAGI::Response::File->new(
            path     => '/srv/reports/monthly.pdf',
            filename => 'monthly.pdf',    # downloaded under this name
        );
        await $response->call($scope, $receive, $send);
    };

    $app;

=head1 DESCRIPTION

A L<PAGI::Response> that sends one file you've already chosen: the server
opens it and sends it (a C<file> body event, L<PAGI::Spec::Www>), so the
application never reads it. File never turns a request's path into a file
on disk; choosing the file, and refusing paths that escape a directory, is
yours.

What you give is checked when you build the response. The file is looked
at each time the response is sent, so the same response serves a file
that's replaced on disk as it is then, with its own length and validators.
For that reason C<status> and C<headers> give what you configured: the
length, ETag and Last-Modified are worked out per request, from the file.

A missing, unreadable or non-regular file dies when the response is sent,
before anything goes out, so the server answers with a 500. Check that the
file is there first if a missing one should be a 404.

File isn't a L<PAGI::Response::Stream>: it sends one event, the server
sends the file, and there's no body of yours to run or cancel.

=head1 CONSTRUCTOR ARGUMENTS

=over 4

=item path

Required. The file, as an absolute path: the server opens it, not your
process's working directory, so a relative path dies (make one absolute
with C<< File::Spec->rel2abs >>). An object that overloads stringification,
such as L<Path::Tiny>, is its string.

=item filename

The name the browser saves the file under: sends
C<Content-Disposition: attachment; filename="...">. A name that isn't
printable ASCII is sent as C<filename*=UTF-8''...> (RFC 6266, RFC 8187).
It also picks the content type, by its extension, when you give none.

=item inline

True to send C<Content-Disposition: inline>, with the filename if you gave
one: shown in the browser rather than saved.

=item content_type

The type, sent as given. Without one, it's named by the extension of the
filename, else of the path, from a short table of common types; anything
else is C<application/octet-stream>. No charset is added: File sends bytes
it hasn't read, so give the type with its charset when you know it.

=item status

200 unless you give one. Not 206, which File sends for a Range request, and
not a status with no body (1xx, 204, 205, 304).

=item headers

As L<PAGI::Response>'s: a header you give is the one sent. File adds the ones
that describe the file, Content-Length, ETag, Last-Modified and
Accept-Ranges, only where you didn't give them, as Starlette's
FileResponse does. A Content-Disposition you give is sent in place of the
one C<filename> and C<inline> would make.

An ETag or Last-Modified of yours is what conditional requests are compared
against, so your own, a digest of the content say, works end to end. A
Content-Length or Content-Range of yours turns ranges off for the response:
File won't send part of the file under a length or range it didn't work
out. Yours have to be right: a Content-Length that isn't the file's ends the
response broken.

=item etag

True (the default) to send a strong ETag for the file as it is, made from
its size and modification time, so servers that each have a copy of the
file with the same time give the same ETag (deploy so the times match);
false to send none.

=item ranges

True (the default) to send C<Accept-Ranges: bytes>.

=back

=head1 METHODS

=head2 prepare

Checks the configuration, as described under L</CONSTRUCTOR ARGUMENTS>, then
does L<PAGI::Response>'s steps and adds the Content-Disposition. A subclass
with arguments of its own extends this.

=head2 prepare_status

The status you gave, else 200, refusing 206 and a status with no body.

=head2 prepare_body

C<undef>: there's no body to buffer, since the server reads the file.

=head2 prepare_content_type

The type you gave, else the one the filename's extension names, else the
path's, else C<application/octet-stream>.

=head2 call

    await $response->call($scope, $receive, $send);

Looks at the file, then sends the start, with the file's Content-Length,
ETag and Last-Modified, and the file. A HEAD request gets the same headers;
the server sends no body.

=head1 CONDITIONAL REQUESTS

A browser that has the file already sends back what it was told about it,
and File answers C<304 Not Modified>, with no body, when the file is
unchanged (RFC 9110 13):

=over 4

=item *

C<If-None-Match> with the ETag sent, File's or yours, as given or weak (C<W/"...">), or in a
list, or C<*>: 304.

=item *

Otherwise C<If-Modified-Since> with a date no earlier than the file's
Last-Modified: 304. A date that isn't an HTTP date is ignored.

=back

When C<If-None-Match> is there it decides alone, and C<If-Modified-Since> is
not looked at. A 304 is sent only for a GET or HEAD of a 200, before any
Range is looked at, and carries the ETag and Last-Modified.

=head1 RANGES

A GET with a C<Range> header gets part of the file, as a download manager
resuming, or a video player seeking, asks for it. File serves one range of
bytes (RFC 9110 14): C<bytes=0-99>, C<bytes=100->, or the last N bytes,
C<bytes=-500>.

=over 4

=item *

A range within the file: C<206 Partial Content>, that part, and a
C<Content-Range> such as C<bytes 0-99/1000>. An end past the file is the
file's end.

=item *

A range starting at or past the end (C<bytes=0-> of an empty file too), or
the last zero bytes (C<bytes=-0>): C<416 Range Not Satisfiable>, with
C<Content-Range: bytes */SIZE>.

=item *

The last N bytes of an empty file: the whole file, a 200 of length 0. RFC
9110 counts that range satisfiable, and a 206 can't say zero bytes.

=item *

Anything else, several ranges, another unit, or a range that doesn't parse,
gets the whole file, as RFC 9110 lets a server do.

=item *

With C<If-Range>, the range is served only if it names the file as it is
now: its ETag, or its Last-Modified date exactly. Otherwise the client gets
the whole file, so it never stitches together parts of two versions.

=back

Ranges are for a GET of a 200: a HEAD, another status, C<< ranges => 0 >>, or
a Content-Length or Content-Range you gave gets the whole file.

=head1 COOKBOOK

=head2 A download, under a name of your choosing

C<filename> is what the browser saves it as, whatever the file on disk is
called, and it picks the type by its extension when you give none:

    PAGI::Response::File->new(path => "/srv/reports/$id.bin", filename => 'Q3 report.pdf');
    # Content-Type: application/pdf
    # Content-Disposition: attachment; filename="Q3 report.pdf"

With C<inline>, the browser shows it instead, a PDF in its viewer say:

    PAGI::Response::File->new(path => '/srv/docs/manual.pdf', inline => 1);
    # Content-Disposition: inline

=head2 Choosing the file from the request

File serves the path you give it, and never maps a request to the disk for
you, so a request can't walk out of your directory with C<../>. Look the
name up instead, and serve only what's there:

    my %DOWNLOADS = (
        manual => { path => '/srv/docs/manual.pdf', filename => 'Manual.pdf' },
        prices => { path => '/srv/docs/prices.csv', filename => 'Prices.csv' },
    );

    my ($name)   = $scope->{path} =~ m{\A/download/(\w+)\z};
    my $download = defined $name ? $DOWNLOADS{$name} : undef;
    my $response = $download
        ? PAGI::Response::File->new(%$download)
        : PAGI::Response::Text->new(status => 404, content => "Not Found\n");

=head2 Ranges: resuming a download, seeking in a video

There's nothing to do: a GET with a C<Range> gets that part. A video player
seeking, or C<curl> resuming, asks for it like this (a 1000-byte file):

    $ curl -i -r 0-99 http://localhost:5000/video
    HTTP/1.1 206 Partial Content
    content-range: bytes 0-99/1000
    content-length: 100
    accept-ranges: bytes

    $ curl -i -H 'Range: bytes=-100' http://localhost:5000/video   # the last 100 bytes
    HTTP/1.1 206 Partial Content
    content-range: bytes 900-999/1000

    $ curl -i -r 5000- http://localhost:5000/video                 # past the end
    HTTP/1.1 416 Range Not Satisfiable
    content-range: bytes */1000

A client resuming a download sends C<If-Range> with the ETag it had. If the
file has changed since, the ETag doesn't match, and it gets the whole new
file, a 200, rather than the end of the new one stuck to the start of the
old:

    $ curl -i -r 0-99 -H 'If-Range: "4714dc29a54bdf6463fda333c919b272"' http://localhost:5000/video
    HTTP/1.1 206 Partial Content          # the same file: the range
    HTTP/1.1 200 OK                       # a changed file: all of it

Turn them off with C<< ranges => 0 >>, for a file that's still being
written, say, where a part of it now may not be a part of it later: the
whole file is sent, and C<Accept-Ranges> isn't.

=head2 The ETag, and the 304

Each response carries an ETag, a digest of the file's size and modification
time, and its Last-Modified:

    $ curl -i http://localhost:5000/logo.png
    HTTP/1.1 200 OK
    etag: "4714dc29a54bdf6463fda333c919b272"
    last-modified: Sat, 28 Nov 2026 01:02:27 GMT

A browser keeps them with the file. When it asks for the file again, it
sends them back, and if the file hasn't changed it's told so, with no body,
and uses its copy:

    $ curl -i -H 'If-None-Match: "4714dc29a54bdf6463fda333c919b272"' http://localhost:5000/logo.png
    HTTP/1.1 304 Not Modified

    $ curl -i -H 'If-Modified-Since: Sat, 28 Nov 2026 01:02:27 GMT' http://localhost:5000/logo.png
    HTTP/1.1 304 Not Modified

How long a browser may use its copy before it asks again is yours to say,
with C<Cache-Control>, and you should: File sends none, and without one a
browser or a cache may guess, and keep using its copy for a while without
asking, often a tenth of the time since Last-Modified (RFC 9111 4.2.2). To
have it ask every time, and get a 304 when nothing has changed:

    PAGI::Response::File->new(path => $path, headers => [['cache-control', 'no-cache']]);

To let it keep a copy for an hour without asking:

    PAGI::Response::File->new(path => $path, headers => [['cache-control', 'max-age=3600']]);

The ETag and Last-Modified both come from the file's modification time, so
they're the same on every server only if the file's time is: deploy with
the times kept (C<rsync -t>, or a package). Where they differ, a browser
moving between servers sends an ETag the next server doesn't have, and gets
the whole file again rather than a 304, from every server whose time
differs. With C<< etag => 0 >> it asks with Last-Modified alone, and gets a
304 from a server whose copy is no newer than the one it has, so only
servers with a newer copy send it again.

=head2 A temporary file

File reads the path when the response is sent, not when you build it, so a
L<File::Temp> object, which removes its file when it goes away, has to live
until C<call> returns:

    my $tmp = File::Temp->new;
    print {$tmp} $report;
    close $tmp;
    await PAGI::Response::File->new(path => "$tmp", filename => 'report.csv')->call($scope, $receive, $send);
    # $tmp goes here, and its file with it

For data you have in memory, L<PAGI::Response::Filehandle> sends it without
writing a file at all.

=head1 SEE ALSO

L<PAGI::Response>, L<PAGI::Spec::Www> (the C<file> body event)

=cut

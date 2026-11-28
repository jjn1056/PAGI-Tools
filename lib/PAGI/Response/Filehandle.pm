package PAGI::Response::Filehandle;

use v5.24;
use warnings;
use parent 'PAGI::Response';
use Carp ();
use Scalar::Util ();
use PAGI::Utils ();

# The handle, checked, kept for send_body, then the base's steps; then the
# headers only a handle can tell: its size, when it has one, and a
# Content-Disposition from filename and inline, unless yours is there.
sub prepare {
    my ($self, $args) = @_;
    my $fh = $args->{fh};
    Carp::croak('fh is required: an open filehandle to send') unless defined $fh;
    Carp::croak('fh must be an open filehandle') unless defined Scalar::Util::openhandle($fh);
    Carp::croak('a filehandle response has no content: give fh, not content') if exists $args->{content};
    my $filename = PAGI::Utils::as_string($args->{filename}, 'filename');
    Carp::croak('filename contains a control character')
        if defined $filename && $filename =~ /[\x00-\x1F\x7F]/;
    for my $header (@{ $args->{headers} // [] }) {
        (my $name = $header->[0]) =~ tr/A-Z/a-z/;
        Carp::croak('Filehandle sets content-length itself: give length to send part of the handle')
            if $name eq 'content-length';
    }
    $self->{fh}     = $fh;
    $self->{offset} = $args->{offset};
    $self->{length} = $args->{length};
    $self->SUPER::prepare($args);

    my $size = _size($fh, $args->{offset} // 0, $args->{length});
    push @{ $self->{headers} }, ['content-length', $size] if defined $size;
    my $has_disposition = grep { $_->[0] eq 'content-disposition' } @{ $self->{headers} };
    push @{ $self->{headers} },
        ['content-disposition', PAGI::Utils::content_disposition($args->{inline} ? 'inline' : 'attachment', $filename)]
        if !$has_disposition && (defined $filename || $args->{inline});
    return;
}

# The status: yours, else 200, and not one with no body: the handle is sent.
sub prepare_status {
    my ($self, $args) = @_;
    my $status = $self->SUPER::prepare_status($args);
    Carp::croak("status $status has no body to send: a filehandle response always sends one")
        if $status =~ /\A1\d\d\z/ || $status eq '204' || $status eq '205' || $status eq '304';
    return $status;
}

# No body to buffer: the server reads the handle when the response is sent.
sub prepare_body { return undef }

# The type you gave, else application/octet-stream: a handle has no name to
# tell its type by.
sub prepare_content_type {
    my ($self, $args) = @_;
    return $args->{content_type} if exists $args->{content_type};
    return 'application/octet-stream';
}

# The one body event: the handle, and the slice you asked for.
sub send_body {
    my ($self, $send) = @_;
    return $send->({
        type => 'http.response.body',
        fh   => $self->{fh},
        (defined $self->{offset} ? (offset => $self->{offset}) : ()),
        (defined $self->{length} ? (length => $self->{length}) : ()),
    });
}

# How many bytes will be sent: the length you gave, else what a plain file
# holds past the offset (never less than none); else unknown, undef, for a
# handle with no size, in memory or a pipe.
sub _size {
    my ($fh, $offset, $length) = @_;
    return $length if defined $length;
    return undef unless -f $fh;
    my $left = (-s _) - $offset;
    return $left > 0 ? $left : 0;
}

1;

=encoding UTF-8

=head1 NAME

PAGI::Response::Filehandle - a response that sends an open filehandle

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Response::Filehandle;

    my $app = async sub ($scope, $receive, $send) {
        die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
        my $csv = "name,city\nAda,London\n";
        open my $fh, '<', \$csv or die "can't open the report: $!\n";
        await PAGI::Response::Filehandle->new(
            fh           => $fh,
            content_type => 'text/csv; charset=utf-8',
            filename     => 'report.csv',
        )->call($scope, $receive, $send);
        close $fh;                                  # yours to close
    };

    $app;

=head1 INHERITANCE

    PAGI::Response::Filehandle
      PAGI::Response
        PAGI::App
          Class::Tiny::Object

=head1 DESCRIPTION

A L<PAGI::Response> that sends a filehandle you already have open: an
in-memory file, an unlinked temporary file, a handle another library gave
you. It sends the handle in one C<http.response.body> event, as C<fh>, and
the server reads it and sends what it reads.

For a file on disk you can name by its path, use L<PAGI::Response::File>
instead. It sends the path, which the server can read without blocking, and
it does what a handle can't: an ETag and Last-Modified, Range requests, and
a 304 for a client that has the file already.

=head2 The handle is yours

The server never closes it. Close it after C<call> returns: by then the
server has sent what it read, so closing it then is safe.

Open it C<:raw> (an in-memory handle on a byte string is raw already). The
server reads bytes and sends them as they are; a handle with an encoding
layer would give it characters.

=head2 What the server does with it

How a server reads a handle is its business, and PAGI::Server, as it stands,
is worth knowing about before you send a big one. Over HTTP/1.1 it reads the
whole handle, and holds it in memory, before it sends any of it; over
HTTP/2 it reads and sends a chunk at a time. Either way each read is a
plain, blocking one, so a slow handle, a pipe waiting on another process
say, holds up every other request on that server until it answers. Small
handles, and handles on memory or a disk, are fine.

=head1 CONSTRUCTOR ARGUMENTS

As L<PAGI::Response>'s, with these differences. Not C<content>: a
filehandle response's body is the handle.

=over 4

=item fh

Required: the open filehandle to send, a glob reference
(C<open my $fh, ...>) or an L<IO::Handle> object.

=item content_type

C<application/octet-stream> unless you give one: a handle has no name to
tell its type by.

=item status

200 unless you give one, and not a status with no body (1xx, 204, 205,
304): the handle is always sent.

=item offset, length

Where in the handle to start, and how many bytes to send: a slice. Without
them, the whole handle from where it is.

=item filename, inline

A Content-Disposition, as L<PAGI::Response::File> makes one: C<filename> is
the name a browser saves it as, and C<inline> asks it to show the file
rather than download it. A Content-Disposition in C<headers> is sent instead.

=item headers

As L<PAGI::Response>'s, except Content-Length, which the class sets: giving
one dies. It's sent when the size is known: C<length>, if you give it; else,
for a handle on a plain file, the file's size less C<offset> (and C<0> past
the end). An in-memory handle, or a pipe, has no size, and the body goes
without one, chunked on HTTP/1.1.

=back

=head1 METHODS

=head2 prepare

Checks the handle and the headers, does L<PAGI::Response>'s steps, then adds
the Content-Length, when it's known, and the Content-Disposition.

=head2 prepare_status

The status you gave, else 200, refusing one with no body.

=head2 prepare_body

C<undef>: there's no body to buffer.

=head2 prepare_content_type

The type you gave, else C<application/octet-stream>.

=head2 send_body

    await $response->send_body($send);

Sends the handle, as one C<http.response.body> event with C<fh>, and
C<offset> and C<length> when you gave them.

=head1 COOKBOOK

=head2 A download made in memory

Build the data, encode it, open a handle on it, and send it under a name. A
handle on a string reads bytes, so encode characters first:

    use v5.40;
    use utf8;

    my $csv = join '', map { join(',', @$_) . "\n" } ['name', 'city'], ['Zoë', 'Zürich'];
    utf8::encode($csv);
    open my $fh, '<', \$csv or die "can't open the report: $!\n";
    await PAGI::Response::Filehandle->new(
        fh           => $fh,
        content_type => 'text/csv; charset=utf-8',
        filename     => 'report.csv',
    )->call($scope, $receive, $send);
    close $fh;

    # HTTP/1.1 200 OK
    # content-type: text/csv; charset=utf-8
    # content-disposition: attachment; filename="report.csv"
    # transfer-encoding: chunked

An in-memory handle has no size to send, so the body goes chunked. If you
want a Content-Length, give C<< length => length $csv >>, the bytes.

=head2 A temporary file nobody else can see

Open a file with no name, C<undef>, and Perl makes an anonymous temporary
file, already removed from its directory: write to it, go back to the
start, and send it. It's a real file, so its size is sent, and it goes away
when the handle is closed:

    open my $fh, '+>:raw', undef or die "no temporary file: $!\n";
    print {$fh} $generated;
    seek $fh, 0, 0;
    await PAGI::Response::Filehandle->new(fh => $fh, filename => 'export.zip')->call($scope, $receive, $send);
    close $fh;

    # content-length: (its size)
    # content-disposition: attachment; filename="export.zip"

=head2 Part of a handle

C<offset> and C<length> send a slice: one record of a file of fixed-size
records, say, or one member of an archive you've indexed. The Content-Length
is the C<length>:

    open my $fh, '<:raw', $archive or die "can't open $archive: $!\n";
    my ($start, $size) = @{ $index{$member} };
    await PAGI::Response::Filehandle->new(fh => $fh, offset => $start, length => $size)
        ->call($scope, $receive, $send);
    close $fh;

=head2 Ranges, ETags and 304

This class doesn't do them: it can't tell whether a handle has changed, or
how big a pipe is. For a file with a path, send it with
L<PAGI::Response::File>, which does all three (see
L<PAGI::Response::File/COOKBOOK>).

=head1 SEE ALSO

L<PAGI::Response::File>, L<PAGI::Response>, L<PAGI::Spec::Www>

=cut

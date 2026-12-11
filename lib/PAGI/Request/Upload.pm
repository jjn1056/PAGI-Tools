package PAGI::Request::Upload;

use v5.24;
use warnings;
use Future::AsyncAwait;
use PAGI::Utils ();

sub new {
    my ($class, %args) = @_;
    return bless \%args, $class;
}

sub headers      { return $_[0]{headers} }
sub filename     { return $_[0]{filename} }
sub content_type { return $_[0]{content_type} }
sub size         { return $_[0]{size} }

async sub fh { return $_[0]{fh} }

async sub bytes {
    my ($self, %opts) = @_;
    my $size = PAGI::Utils::_handle_read_size($opts{read_size});
    return PAGI::Utils::_read_handle_bytes($self->{fh}, $size);
}

1;

__END__

=head1 NAME

PAGI::Request::Upload - A collected multipart file

=head1 METHODS

C<filename> returns the filename supplied by the client, including an empty
string. C<content_type> is the normalized media type supplied by the part,
or C<undef> when absent or invalid. C<size> counts file octets.

C<headers> returns the read-only L<PAGI::Headers> for the file part.
For example, to read the declared charset when present:

    my $params = $upload->headers->content_type_parameters // {};
    my $charset = $params->{charset};

C<< await $upload->fh >> returns the same raw, seekable filehandle on
every call. Its cursor starts at byte zero and advances as you read.
Use C<seek($fh, 0, 0)> to read it again. Leave the handle open and treat
its contents as read-only while using the upload. You can keep the
handle after releasing the upload.

C<< await $upload->bytes >> reads the whole file and preserves the
handle's current position. To choose how many bytes to read at a time
from the stored handle, pass C<read_size> (a positive integer, default
128 KiB). Reads from a disk-backed handle are synchronous.

    my $bytes = await $upload->bytes(read_size => 32 * 1024);

For routes that collect uploads, we recommend L<PAGI::Middleware::BodyLimit>
to cap the incoming request before building a string from the file.

See L<PAGI::Request/uploads> and L<PAGI::Request/store_body>.

=cut

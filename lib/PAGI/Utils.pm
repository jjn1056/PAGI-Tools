package PAGI::Utils;

use v5.24;
use warnings;
use Carp ();
use Encode ();
use overload ();

# The classes that call these on your behalf, so a croak names your line,
# not theirs: Carp skips the frames of a package this trusts. Carp's trust
# runs up @ISA from a subclass, not down, so each calling class is named;
# add a class here when it calls these (its tests' "at your line" checks
# fail until it is).
our @CARP_NOT = qw(PAGI::Response PAGI::Response::Text PAGI::Response::File PAGI::Response::Redirect);

# A value stringified: a string as it is, an object that overloads
# stringification as its string, undef as undef. Any other reference
# croaks, naming the argument. For a value an object is a reasonable thing
# to give for (a path, a URL, text); where only a string makes sense, check
# for a string instead.
sub stringified {
    my ($value, $name) = @_;
    return undef unless defined $value;
    Carp::croak("$name must be a string, or an object that stringifies")
        if ref $value && !overload::Method($value, '""');
    return "$value";
}

# Common file extensions and the media types they name.
my %MEDIA_TYPE = (
    html => 'text/html', htm => 'text/html', css => 'text/css', js => 'application/javascript',
    json => 'application/json', xml => 'application/xml', txt => 'text/plain', csv => 'text/csv',
    pl => 'text/plain', md => 'text/plain', png => 'image/png', jpg => 'image/jpeg',
    jpeg => 'image/jpeg', gif => 'image/gif', svg => 'image/svg+xml', ico => 'image/x-icon',
    webp => 'image/webp', woff => 'font/woff', woff2 => 'font/woff2', ttf => 'font/ttf',
    otf => 'font/otf', eot => 'application/vnd.ms-fontobject', pdf => 'application/pdf',
    zip => 'application/zip', gz => 'application/gzip', tar => 'application/x-tar',
    mp3 => 'audio/mpeg', mp4 => 'video/mp4', webm => 'video/webm', ogg => 'audio/ogg',
    wav => 'audio/wav',
);

# The media type a name's last extension names, from the table above, or
# undef: no name, no extension, or one the table doesn't have.
sub media_type_for {
    my ($name) = @_;
    return undef unless defined $name;
    my ($extension) = $name =~ /\.([^.\/]+)\z/;
    return defined $extension ? $MEDIA_TYPE{ lc $extension } : undef;
}

# One more header, [$name, $value], on a list of them, unless one of that
# name is there already, in any case of letters. For a class adding a header
# of its own to the ones its parent prepared: yours, and what the parent
# worked out, stay the ones sent.
sub add_header_unless_present {
    my ($headers, $name, $value) = @_;
    return if grep { lc $_->[0] eq lc $name } @$headers;
    push @$headers, [$name, $value];
    return;
}

# A Content-Disposition value (RFC 6266): a printable ASCII filename quoted,
# with " and \ escaped; any other as RFC 8187 UTF-8, percent-encoded.
sub content_disposition {
    my ($disposition, $filename) = @_;
    return $disposition unless defined $filename;
    if ($filename =~ /\A[\x20-\x7E]*\z/) {
        (my $quoted = $filename) =~ s/(["\\])/\\$1/g;
        return qq{$disposition; filename="$quoted"};
    }
    my $encoded = Encode::encode('UTF-8', $filename);
    $encoded =~ s/([^A-Za-z0-9!#\$&+\-.^_`|~])/sprintf '%%%02X', ord $1/ge;
    return "$disposition; filename*=UTF-8''$encoded";
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Utils - Small functions the rest of PAGI::Tools shares

=head1 SYNOPSIS

    use PAGI::Utils;

    my $path = PAGI::Utils::stringified($args{path}, 'path');

=head1 DESCRIPTION

Plain functions, not methods, and nothing is exported: call each by its full
name.

=head1 FUNCTIONS

=head2 stringified

    my $string = PAGI::Utils::stringified($value, $name);

C<$value> as a string: a string or a number as it is, an object that
overloads stringification (a L<URI>, a L<Path::Tiny>) as its string, and
C<undef> as C<undef>. Any other reference, a hash or array reference say, or
an object that doesn't stringify, dies, naming the argument:

    path must be a string, or an object that stringifies

Interpolating a reference wouldn't die: it would make a string like
C<HASH(0x7fc1ad00aca8)>, and send that.

It's for values where an object is a reasonable thing to give: PAGI::Tools'
responses use it for the text, paths and URLs you give them, and the error
names your line. Where only a string makes sense, a filename say, check for
a string instead: C<stringified> would let any object that stringifies
through.

=head2 content_disposition

    my $value = PAGI::Utils::content_disposition('attachment', $filename);
    # attachment; filename="report.pdf"
    # attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf

A Content-Disposition header value (RFC 6266): C<$disposition>, C<attachment>
or C<inline>, then the filename, if there is one. A filename of printable
ASCII is quoted, with C<"> and C<\> escaped; any other, characters outside
ASCII say, is sent as RFC 8187 UTF-8, percent-encoded, which browsers
decode. Give the filename as characters. It doesn't check the filename: a
control character in it is yours to refuse, as PAGI::Tools' responses do.

=head2 add_header_unless_present

    PAGI::Utils::add_header_unless_present($headers, location => $url);

Adds C<[$name, $value]> to C<$headers>, a C<[[name, value], ...]> list,
unless a header of that name is there already; names are compared without
regard to case. It returns nothing. This is how a response class adds a
header of its own in C<prepare_headers>, after its parent's: a header you
gave the response, or one the parent worked out, is left as the one sent.

    sub prepare_headers ($self, $args, %prepared) {
        my $headers = $self->SUPER::prepare_headers($args, %prepared);
        PAGI::Utils::add_header_unless_present($headers, 'x-signature' => $self->sign($args));
        return $headers;
    }

=head2 media_type_for

    my $type = PAGI::Utils::media_type_for('report.pdf');   # 'application/pdf'

The media type a file name's last extension names, in any case
(C<REPORT.PDF> too), from a short table of the common ones: web pages,
styles and scripts, JSON, XML, text and CSV, images, fonts, PDF, archives,
audio and video. C<undef> for a name with no extension, or one the table
doesn't have, and for no name. A name may be a path: a dot in a directory
isn't an extension. No charset is added: the name says nothing of one.

=head1 SEE ALSO

L<PAGI::Response>

=cut

package PAGI::Request::MultipartStream;

use v5.24;
use warnings;
use Carp ();
use Future::AsyncAwait;
use HTTP::MultiPartParser 0.02 ();
use Scalar::Util qw(blessed);
use PAGI::Exception::RequestBody ();
use PAGI::Headers ();

sub new {
    my ($class, $request, %opts) = @_;
    my $limit = delete $opts{max_parts} // 1000;
    Carp::croak('Unknown options to multipart_stream: ' . join(', ', sort keys %opts)) if %opts;
    my $headers = $request->headers;
    PAGI::Exception::RequestBody->throw(
        status_code => 415, reason => 'unsupported_media_type',
        client_message => 'Expected a multipart/form-data body.',
    ) unless ($headers->content_type // '') eq 'multipart/form-data';

    my $boundary = $headers->content_type_parameters->{boundary};
    my $count = 0;
    # One receive can yield several headers and chunks. An undef marks a part end.
    my @events;
    my $parser = eval {
        HTTP::MultiPartParser->new(
            boundary => $boundary,
            on_header => sub {
                my ($lines) = @_;
                PAGI::Exception::RequestBody->throw(
                    status_code => 413, reason => 'too_many_parts',
                    client_message => "Multipart body exceeds the $limit-part limit.",
                ) if ++$count > $limit;
                my @pairs = map { [split /:[ \t]*/, $_, 2] } @$lines;
                push @events, PAGI::Headers->new(\@pairs);
            },
            on_body => sub {
                my ($bytes, $final) = @_;
                push @events, $bytes if length $bytes;
                push @events, undef if $final;
            },
        );
    };
    PAGI::Exception::RequestBody->throw(
        status_code => 400, reason => 'invalid_multipart',
        client_message => 'Missing or invalid multipart boundary.', cause => $@,
    ) unless $parser;
    my $body = $request->body_stream;
    return bless { body => $body, parser => $parser, events => \@events }, $class;
}

# Leave the queue intact when the caller only needs to know whether input remains.
async sub _fill {
    my ($self) = @_;
    die $self->{failure} if $self->{failure};
    while (!@{$self->{events}}) {
        return 0 if $self->{eof};
        my $bytes = await $self->{body}->next_chunk;
        my $ok = eval {
            if (defined $bytes) {
                $self->{started} = 1;
                $self->{parser}->parse($bytes);
            } else {
                $self->{eof} = 1;
                $self->{parser}->finish if $self->{started};
            }
            1;
        };
        unless ($ok) {
            my $error = $@;
            $error = PAGI::Exception::RequestBody->new(
                status_code => 400, reason => 'invalid_multipart',
                client_message => 'Invalid or incomplete multipart body.', cause => $error,
            ) unless blessed($error) && $error->isa('PAGI::Exception::RequestBody');
            die $self->{failure} = $error;
        }
    }
    return 1;
}

async sub next {
    my ($self) = @_;
    while (await $self->_fill) {
        my $event = shift @{$self->{events}};
        next unless ref $event;  # drain any unread bytes from the preceding part
        $self->{active} = $event;
        return bless {
            stream => $self, headers => $event, size => 0,
            disposition => $event->content_disposition_parameters // {},
        }, 'PAGI::Request::Part';
    }
    delete $self->{active};
    return undef;
}

package PAGI::Request::Part;
use Future::AsyncAwait;

sub name     { return $_[0]{disposition}{name} }
sub filename { return $_[0]{disposition}{filename} }
sub is_file  { return defined $_[0]{disposition}{filename} }

sub headers      { return $_[0]{headers} }
sub content_type { return $_[0]->headers->content_type }
sub size { return $_[0]{size} }

async sub next_chunk {
    my ($self) = @_;
    my $stream = $self->{stream};
    return undef unless $stream->{active} && $stream->{active} == $self->{headers};
    return undef unless await $stream->_fill;
    my $bytes = shift @{$stream->{events}};
    if (defined $bytes) { $self->{size} += length $bytes }
    else { delete $stream->{active} }
    return $bytes;
}

1;

__END__

=head1 NAME

PAGI::Request::MultipartStream - Read a multipart upload one part at a time

=head1 METHODS

=head2 next

    my $part = await $parts->next;

Obtain the reader with C<< $request->multipart_stream >>. C<next> yields a
L<PAGI::Request::Part> in wire order, or C<undef> at the end of the
HTTP body. Advancing drains the previous part. A retained previous part
then yields EOF. Await one operation at a time.

Drive the iterator to EOF to confirm completion. A client disconnect
before the final HTTP request event raises L<PAGI::Exception::ClientDisconnect>,
even if the multipart closing delimiter arrived earlier. A normally
completed empty body has zero parts. A malformed or unfinished nonempty
body fails with L<PAGI::Exception::RequestBody> (400, C<invalid_multipart>).

Every part counts toward the reader's C<max_parts> limit, including
unnamed parts and parts you skip. When a receive contains the first excess
header, the pending C<next> or C<next_chunk> fails with
L<PAGI::Exception::RequestBody> (413, C<too_many_parts>). Several headers
can arrive together, so even the first C<next> can report the limit.

=head1 PARTS

See L<PAGI::Request::Part> for field and file metadata, chunk reads, and
an example that reads a title and streams each uploaded document.
The runnable app is F<examples/request/multipart-parts.pl>.

=cut

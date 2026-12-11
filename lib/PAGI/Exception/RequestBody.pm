package PAGI::Exception::RequestBody;

use v5.24;
use warnings;
use parent 'PAGI::Exception::HTTP';

sub new {
    my $class = shift;
    my %args = @_ == 1 && ref $_[0] eq 'HASH' ? %{$_[0]} : @_;
    my $reason = delete $args{reason};
    my $self = $class->SUPER::new(%args);
    $self->{reason} = $reason;
    return $self;
}

sub reason { return $_[0]{reason} }

1;

__END__

=head1 NAME

PAGI::Exception::RequestBody - An HTTP error while collecting or decoding a request body

=head2 reason

C<too_large> means L<PAGI::Middleware::BodyLimit> rejected the declared or received body size (413).
C<invalid_json> means the complete body could not be decoded as JSON
(400). For C<text>, C<unsupported_charset> means the declared charset is
unknown (415), and C<invalid_encoding> means strict decoding failed (400).
For URL-encoded forms, C<unsupported_media_type> means the
Content-Type was missing or unsupported (415), C<too_many_fields> means
the form exceeded its field count limit (413), and C<invalid_encoding>
means strict UTF-8 decoding failed (400). The multipart reader also uses
C<unsupported_media_type> for an unsupported Content-Type (415),
C<invalid_multipart> for an unusable boundary or malformed body (400),
and C<too_many_parts> when the body exceeds the multipart part limit (413).

L<PAGI::Exception::HTTP> supplies C<status_code>, C<client_message>
and C<cause>. Applications can log the decoder's C<cause> and send the
C<client_message> to the caller.

=cut

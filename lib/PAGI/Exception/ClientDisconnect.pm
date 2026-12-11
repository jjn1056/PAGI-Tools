package PAGI::Exception::ClientDisconnect;

use v5.24;
use warnings;
use overload '""' => sub { "Request body incomplete: client disconnected ($_[0]{reason})" }, fallback => 1;

sub new {
    my ($class, %args) = @_;
    return bless { reason => $args{reason} // 'disconnect' }, $class;
}

sub reason { return $_[0]{reason} }

1;

__END__

=head1 NAME

PAGI::Exception::ClientDisconnect - The HTTP connection ended before the request body was complete

=head1 DESCRIPTION

L<PAGI::Request/body> and L<PAGI::Request::BodyStream/next_chunk> fail
with this exception when the client disconnects before the final body
event. See L<PAGI::Request/Detecting an interrupted upload> for a handler
that catches it.

=head2 reason

Returns the connection's C<disconnect_reason> token, such as
C<client_closed>, or C<disconnect> when the reason is unavailable.

=cut

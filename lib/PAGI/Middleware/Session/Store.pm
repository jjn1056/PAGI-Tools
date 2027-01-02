package PAGI::Middleware::Session::Store;

use v5.24;
use warnings;

sub new {
    my ($class, %args) = @_;
    return bless { %args }, $class;
}

1;

__END__

=head1 NAME

PAGI::Middleware::Session::Store - Async session storage contract

=head1 DESCRIPTION

The constructor blesses the supplied options for stores that subclass
this package. L<PAGI::Middleware::Session> also accepts unrelated objects
implementing the three methods below. Each returns a Future. Let storage
failures reach the caller.

=head2 get($value)

Look up the opaque value received from the client. Return a detached
hashref or undef for a miss. The record holds JSON-compatible user data
alongside C<_id>, C<_created>, C<_last_access> and C<_expires> (epoch
seconds for the timestamps). Preserve metadata. Treat input as untrusted.

=head2 set($id, $record)

Snapshot the record and return the value the state object must send to
the client. This can be the server-side ID or an encoded record.
Keep updates to existing records conditional so a late save cannot bring
a deleted session back. Reclaim expired records in the store.

=head2 delete($id)

Remove the server-side record. Resolve to 1 on success and 0 if it was
already gone or expired. Rotation requires a successful removal so a
delayed request cannot restore a logged-out session. Logout itself
accepts either result.

A self-contained cookie store has no server-side record to remove and
returns 1. The client still receives a request to clear the cookie.

=cut

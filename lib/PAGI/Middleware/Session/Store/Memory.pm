package PAGI::Middleware::Session::Store::Memory;

use v5.24;
use warnings;
use Future ();
use JSON::MaybeXS ();

sub new { bless { records => {}, sweep_at => 0 }, shift }

sub _live {
    my ($entry, $now) = @_;
    return $entry && (!defined $entry->{expires} || $entry->{expires} > $now);
}

sub get {
    my ($self, $id) = @_;
    my $entry = $self->{records}{$id} or return Future->done(undef);
    unless (_live($entry, time)) {
        delete $self->{records}{$id};
        return Future->done(undef);
    }
    my $data = JSON::MaybeXS::decode_json($entry->{json});
    # Distinguish a delayed update from the first save of a new ID.
    $data->{_loaded_id} = $id;
    return Future->done($data);
}

sub set {
    my ($self, $id, $data) = @_;
    my $records = $self->{records};
    my $now = time;
    if ($now >= $self->{sweep_at}) {
        for my $key (keys %$records) {
            delete $records->{$key} unless _live($records->{$key}, $now);
        }
        $self->{sweep_at} = $now + 60;
    }

    my %copy = %$data;
    my $loaded = delete $copy{_loaded_id};
    return Future->fail("Session no longer exists\n")
        if defined $loaded && $loaded eq $id && !_live($records->{$id}, $now);

    $records->{$id} = {
        expires => $copy{_expires},
        json    => JSON::MaybeXS::encode_json(\%copy),
    };
    return Future->done($id);
}

sub delete {
    my ($self, $id) = @_;
    my $old = delete $self->{records}{$id};
    return Future->done(_live($old, time) ? 1 : 0);
}

1;

__END__

=head1 NAME

PAGI::Middleware::Session::Store::Memory - Development sessions for one worker

=head1 DESCRIPTION

Each C<new> instance has its own records. Share that instance explicitly
to share data in one process. Restarting loses the data. Multiple workers
need a shared store. See L<PAGI::Middleware::Session::Store> for the
C<get>, C<set> and C<delete> contract.

Reads check expiry. Writes reclaim expired records at most once per
minute. Concurrent edits to a live record use the last completed save.
An update to an expired or deleted ID fails.

=cut

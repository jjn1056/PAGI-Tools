package EchoRoom;

use v5.40;
use Future;

sub new ($class, $id) {
    return bless {
        id => $id, visits => 0, sockets => {}, history => [],
        last_seen => time, cleared => 0,
    }, $class;
}

sub id      ($self) { return $self->{id} }
sub history ($self) { return $self->{history} }
sub cleared ($self) { return $self->{cleared} }
sub touch   ($self) { $self->{last_seen} = time }

sub expired ($self, $now) {
    return !keys(%{$self->{sockets}}) && $now - $self->{last_seen} > 3600;
}

sub add_socket ($self, $ws) {
    my $visit = ++$self->{visits};
    my $kind = 'resumed';
    $kind = 'additional connection' if keys %{$self->{sockets}};
    $kind = 'first visit' if $visit == 1;
    $self->{sockets}{$visit} = $ws;
    return ($visit, $kind);
}

# Terminal notification and handler exit may arrive in either order.
sub remaining_visits ($self, $ending = undef) {
    my $sockets = $self->{sockets};
    return keys(%$sockets) - (defined $ending && exists $sockets->{$ending} ? 1 : 0);
}

sub remove_socket ($self, $visit) {
    delete $self->{sockets}{$visit};
    $self->touch;
    return scalar keys %{$self->{sockets}};
}

sub echo ($self, $text) {
    my $entry = { sent => $text, echo => join('', reverse($text =~ /\X/g)) };
    my $history = $self->{history};
    push @$history, $entry;
    shift @$history if @$history > 30;
    return $entry;
}

sub clear ($self) {
    $self->{cleared} = 1;
    my @connected = grep { $_->is_connected } values %{$self->{sockets}};
    return Future->wait_all(map { $_->close(4001, 'Session cleared') } @connected);
}

1;

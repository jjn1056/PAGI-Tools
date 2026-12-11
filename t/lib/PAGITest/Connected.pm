package PAGITest::Connected;

# Scopes for PAGI::WebSocket unit tests. Every scope carries
# pagi.connection, as PAGI::Spec::Www requires of a server. A receive built by
# receive_from records a terminal event on that connection before handing it
# out, in the order a server does, so helpers read the same terminal facts
# they would under PAGI::Server. The mapping follows PAGI::Test::WebSocket.

use strict;
use warnings;
use Exporter 'import';
use Future;
use PAGI::Test::ConnectionState;

our @EXPORT_OK = qw(ws_scope receive_from send_to);

sub ws_scope {
    my (%extra) = @_;
    return {
        type    => 'websocket',
        headers => [],
        %extra,
        'pagi.connection' => PAGI::Test::ConnectionState->new(websocket => 1),
    };
}

# Returns a receive coderef yielding @events in order, then undef.
sub receive_from {
    my ($scope, @events) = @_;
    my $connection = $scope->{'pagi.connection'};
    return sub {
        my $event = shift @events;
        _record_terminal($connection, $event) if $event;
        return Future->done($event);
    };
}

# Returns a send coderef that pushes each event onto @$sent and records on the
# scope's connection what a server records: websocket.accept starts
# the response, and an HTTP refusal completes
# with its final body. An application's websocket.close is answered at once,
# as a cooperative peer does (PAGI::Test::WebSocket's default close_mode), so
# the closing handshake completes.
sub send_to {
    my ($scope, $sent) = @_;
    my $connection = $scope->{'pagi.connection'};
    return sub {
        my ($event) = @_;
        push @$sent, $event;
        my $type = $event->{type} // '';
        if ($type eq 'websocket.accept'
            || $type eq 'http.response.start') {
            $connection->_mark_response_started;
        }
        elsif ($type eq 'http.response.body' && !$event->{more}) {
            $connection->_mark_complete;
        }
        elsif ($type eq 'websocket.close' && $connection->is_connected) {
            $connection->_set_peer_close($event->{code} // 1000, $event->{reason} // '');
            $connection->_mark_complete;
        }
        return Future->done;
    };
}

sub _record_terminal {
    my ($connection, $event) = @_;
    return unless $connection->is_connected;
    my $type = $event->{type} // '';

    if ($type eq 'websocket.disconnect') {
        my $code = $event->{code};
        if (defined $code && $code == 1006) {
            # No peer Close frame: an abnormal end.
            $connection->_set_peer_close(1006, undef);
            $connection->_mark_disconnected($event->{reason} // 'client_closed');
        }
        else {
            # A peer Close, answered: clean completion carrying the peer's
            # code, or 1005 when its Close carried none.
            $connection->_set_peer_close(
                $code // 1005, defined $code ? ($event->{reason} // '') : undef,
            );
            $connection->_mark_complete;
        }
    }
    return;
}

1;

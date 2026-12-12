package PAGI::HTTPConnection::_Protocol;
use strict;
use warnings;
use namespace::autoclean;
use parent 'PAGI::HTTPConnection';
use Carp qw(croak);
use Future::AsyncAwait;
use Future;
use overload ();
use JSON::MaybeXS ();
use PAGI::Utils ();
use Scalar::Util qw(blessed weaken);

sub prepare {
    my ($self, $args) = @_;
    my $class = ref $self;
    my ($scope, $receive, $send) = @{$args}{qw(scope receive send)};

    croak "$class requires scope hashref"
        unless $scope && ref($scope) eq 'HASH';
    croak "$class requires receive coderef"
        unless $receive && ref($receive) eq 'CODE';
    croak "$class requires send coderef"
        unless $send && ref($send) eq 'CODE';
    my $type = $class->_scope_type;
    croak "$class requires scope type '$type', got '$scope->{type}'"
        unless ($scope->{type} // '') eq $type;
    croak "$class requires a pagi.connection object"
        unless blessed($scope->{'pagi.connection'});

    $self->SUPER::prepare($args);
    $self->{receive} = $receive;
    $self->{send} = $send;
    $self->{_connection_state} = $class->_initial_state;
    $self->{_on_error} = [];
    weaken(my $weak_self = $self);
    $self->connection->on_end(sub { $weak_self->{_on_error} = [] if $weak_self });
    return;
}

# The server orders sends. Retain each one so a cancelled application
# waiter cannot abandon middleware that has already taken the event.
sub _wire_send {
    my ($self, $event) = @_;
    return Future->call($self->{send}, $event)->retain;
}

sub _forward_send {
    my ($self, $event) = @_;
    return $self->_wire_send($event)->without_cancel;
}

sub _string_value {
    my ($self, $value) = @_;
    return undef unless defined $value;
    return $value unless ref $value;
    return overload::Method($value, '""') ? "$value" : undef;
}

sub _handshake_headers {
    my ($self, $headers) = @_;
    $headers = $headers->to_pairs if blessed($headers) && $headers->isa('PAGI::Headers');
    croak 'handshake headers must be a list of pairs or a flat list'
        unless ref($headers) eq 'ARRAY';
    my @items = @$headers;
    my @pairs;
    my $nested = @items && ref($items[0]) eq 'ARRAY';
    while (@items) {
        my $pair = $nested ? shift @items : [splice @items, 0, 2];
        croak 'handshake headers require name/value pairs'
            unless ref($pair) eq 'ARRAY' && @$pair == 2;
        my ($name, $value) = @$pair;
        push @pairs, [$name, $self->_string_value($value)];
    }
    return \@pairs;
}

sub json_codec {
    my ($self) = @_;
    return $self->{json_codec} //= JSON::MaybeXS->new(utf8 => 0, allow_nonref => 1);
}

# Historical admission is independent of the live transport state. The
# endpoint observes it while its on_connect hook may still be running.
sub _was_accepted { $_[0]->{_connection_state} ne $_[0]->_initial_state }

sub _pending_protocol_reply {
    my ($self) = @_;
    my $reply = $self->{_reply} or return;
    return $reply->without_cancel->followed_by(sub {
        return Future->done unless $self->{_dispatching};
        # abort() can notify the endpoint before the hook has even
        # received its Future. On an ended scope run_until_end resumes
        # next turn, giving the hook first chance to see the result.
        return $self->connection->run_until_end(sub { Future->done });
    });
}

# The caller subscribes before the send can end this scope.
# It must see the outcome before an endpoint starts cancelling its hook.
sub _begin_reply {
    my ($self) = @_;
    my $reply = $self->{_reply} = Future->new;
    $reply->on_ready(sub { delete $self->{_reply} });
    return ($reply, $reply->without_cancel);
}

sub _send_handshake {
    my ($self, $event) = @_;
    $self->{_accept_attempted} = 1;
    local $self->{_dispatching} = 1;
    my ($reply, $caller) = $self->_begin_reply;
    my $sent = $self->_wire_send($event);
    $sent->on_done(sub {
        # A send discarded after disconnect also succeeds. Only an admitted
        # handshake leaves response_started set when the scope ends.
        my $conn = $self->connection;
        $self->{_connection_state} = $self->_open_state
            if $conn->is_connected || $conn->response_started;
    });
    $sent->on_ready($reply);
    return $caller;
}

sub try_send_json  { my $self = shift; return $self->_try_send('send_json', @_) }

async sub _try_send {
    my ($self, $method, @args) = @_;
    return 0 unless $self->is_connected;
    my $ok = eval { await $self->$method(@args); 1 };
    return 1 if $ok;
    my $error = $@;
    await $self->_trigger_error($error);
    return 0;
}

sub _close_result {
    my ($self) = @_;
    return $self->{_close_send}->without_cancel->then(sub { Future->done($self) });
}

sub _send_close {
    my ($self, $event) = @_;
    $self->{_connection_state} = 'closing';
    local $self->{_dispatching} = 1;
    my ($reply, $caller) = $self->_begin_reply;
    $self->{_close_send} = $reply;
    $self->_wire_send($event)->on_ready(sub {
        my ($ready) = @_;
        if ($ready->is_failed) { $reply->fail($ready->failure) }
        elsif ($ready->is_cancelled) { $reply->fail("Close send was cancelled\n") }
        else { $reply->done }
    });
    return $caller->then(sub { Future->done($self) });
}

sub _refuse {
    my ($self, $label, @targets) = @_;
    my $connection = $self->connection;
    croak "$label requires one response or application object with to_app"
        unless @targets == 1 && blessed($targets[0]) && $targets[0]->can('to_app');
    croak "$label already refusing the connection" if $self->{_refusing};
    croak "$label must wait for the handshake to finish" if $self->{_reply};
    croak "$label requires a live connection with no response started"
        unless $self->connection_state eq $self->_initial_state && !$connection->response_started;
    my $app = PAGI::Utils::to_app($targets[0]);
    $self->{_refusing} = 1;
    # Cancellation belongs to the refusal app. The endpoint only observes
    # when the caller has received the result.
    local $self->{_dispatching} = 1;
    my $observed = $self->{_reply} = Future->new;
    my $refusal = Future->call($app, $self->scope, $self->{receive}, $self->{send});
    $refusal->on_ready(sub {
        delete $self->{_reply};
        delete $self->{_refusing} unless $connection->response_started;
    });
    my $caller = $refusal->then(sub { Future->done(@_) });
    $refusal->on_ready(sub { $observed->done });
    return $caller;
}

# True while the connection is open: answered, and not yet closing, closed or
# disconnected. Synchronous connection facts take precedence over local
# protocol progress.
sub is_connected {
    my $self = shift;
    return $self->connection_state eq $self->_open_state;
}

# Disconnect reason - why the connection closed
# Common values: 'client_closed', 'write_error', 'write_timeout', 'idle_timeout',
# 'read_error', 'protocol_error', 'server_shutdown', 'server_error'
sub disconnect_reason { return $_[0]->connection->disconnect_reason }
sub disconnect_detail { return $_[0]->connection->disconnect_detail }

sub connection_state {
    my ($self) = @_;
    return $self->connection->is_connected ? $self->{_connection_state} : 'closed';
}

sub is_closed {
    my $self = shift;
    return $self->connection_state eq 'closed';
}

sub on_error {
    my ($self, $callback) = @_;
    push @{$self->{_on_error}}, $callback unless $self->is_closed;
    return $self;
}

# Internal: trigger error callbacks
async sub _trigger_error {
    my ($self, $error) = @_;

    for my $cb (@{$self->{_on_error}}) {
        eval {
            await Future->wrap(scalar $cb->($self->_error_callback_args($error)));
        };
        if ($@) {
            warn $self->_on_error_warning_name . " on_error callback error: $@";
        }
    }
}

1;

__END__

=head1 NAME

PAGI::HTTPConnection::_Protocol - Private connection lifecycle support

=head1 DESCRIPTION

Private lifecycle support for L<PAGI::WebSocket> and L<PAGI::SSE>.

=cut

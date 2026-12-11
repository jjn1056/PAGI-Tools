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
    # PAGI::Spec::Www 0.6: servers provide pagi.connection on every scope.
    $class->_require_connection($scope);

    $self->SUPER::prepare($args);
    $self->{receive} = $receive;
    $self->{send} = $send;
    $self->{_connection_state} = $class->_initial_state;
    $self->{_on_error} = [];
    weaken(my $weak_self = $self);
    $self->connection->on_end(sub { $weak_self->_release_callbacks if $weak_self });
    return;
}

# Every send a protocol helper makes comes through here. PAGI::Spec::Www 0.7
# ("Sends Are Sequential") has the server keep a scope's sends in the order
# they were called, so each goes to the server at once and several producers
# on one connection need no queue. A send that dies is a failed Future, as
# from any send. Application waiters are isolated from the wire Future.
sub _wire_send {
    my ($self, $event) = @_;
    my $sent = eval { Future->wrap($self->{send}->($event)) } // Future->fail($@);
    # A middleware send may itself be a suspended async sub. Keep the
    # server's Future alive even if its last application waiter cancels.
    return $sent->retain;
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
        croak 'handshake header name must be an HTTP token'
            unless defined($name) && !ref($name) && $name =~ /\A[!#\$%&'*+.^_`|~0-9A-Za-z-]+\z/;
        $value = $self->_string_value($value);
        croak 'handshake header value must be bytes' unless defined($value) && utf8::downgrade($value, 1);
        push @pairs, [$name, $value];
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

# Install the slot before calling user-supplied send or refusal code: that
# code can end the scope synchronously. Allocate a waiter only on demand.
sub _pending_protocol_reply {
    my ($self) = @_;
    return $self->{_close_send}->without_cancel if $self->{_close_send};
    return unless exists $self->{_admission_waiter};
    return ($self->{_admission_waiter} //= Future->new)->without_cancel;
}

sub _admission_result {
    my ($self, $result, $kind) = @_;
    my $waiter;
    $result->on_ready(sub { $waiter = delete $self->{_admission_waiter} });

    # The caller can cancel a delegated refusal. A wire handshake already
    # handed to the server must continue even if the caller cancels.
    my $caller = $kind eq 'refusal'
        ? $result->then(sub { Future->done(@_) })
        : $result->without_cancel;

    # Let the hook see its result before an endpoint observing disconnect
    # interrupts the remainder of the hook.
    $result->on_ready(sub { $_[0]->on_ready($waiter) if $waiter });
    return $caller;
}

sub _send_handshake {
    my ($self, $event) = @_;
    $self->{_accept_attempted} = 1;
    $self->{_admission_waiter} = undef;
    my $sent = $self->_wire_send($event);
    $sent->on_ready(sub {
        # A server may successfully discard a send after disconnect. If it
        # admitted this handshake first, response_started survives scope end.
        my $conn = $self->connection;
        $self->{_connection_state} = $self->_open_state
            if $_[0]->is_done && ($conn->is_connected || $conn->response_started);
    });
    return $self->_admission_result($sent, 'handshake');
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
    my $settled = $self->{_close_send} = Future->new;
    # Deliver the result to the closing hook before a scope-end observer.
    my $caller = $self->_close_result;
    my $send = $self->_wire_send($event);
    $send->on_ready(sub {
        my ($ready) = @_;
        if ($ready->is_failed) { $settled->fail($ready->failure) }
        elsif ($ready->is_cancelled) { $settled->fail("Close send was cancelled\n") }
        else { $settled->done }
    });
    return $caller;
}

# Admission and helper cleanup use these public capabilities. A version string
# is diagnostic context, not proof that the connection implements the contract.
sub _require_connection {
    my ($class, $scope) = @_;
    my $connection = $scope->{'pagi.connection'};
    my $version = ($scope->{pagi} // {})->{spec_version} // 'unspecified';
    my @required = qw(response_started is_connected on_end disconnect_reason disconnect_detail run_until_end);
    push @required, qw(close_code close_reason) if $scope->{type} eq 'websocket';
    my @missing = blessed($connection)
        ? grep { !$connection->can($_) } @required : @required;
    croak "$class requires pagi.connection capabilities " . join(', ', @missing)
        . " (server reports spec_version $version; current connection contract required)"
        if @missing;
    return $connection;
}

sub _refuse {
    my ($self, $label, @targets) = @_;
    my $connection = $self->connection;
    croak "$label requires one response or application object with to_app"
        unless @targets == 1 && blessed($targets[0]) && $targets[0]->can('to_app');
    croak "$label already refusing the connection" if $self->{_refusing};
    croak "$label must wait for the handshake to finish" if exists $self->{_admission_waiter};
    croak "$label requires a live connection with no response started"
        unless $self->connection_state eq $self->_initial_state && !$connection->response_started;
    my $app = PAGI::Utils::to_app($targets[0]);
    $self->{_refusing} = 1;
    $self->{_admission_waiter} = undef;
    my $refusal = Future->call($app, $self->scope, $self->{receive}, $self->{send});
    # A refusal that starts no response leaves the connection available for another attempt.
    $refusal->on_ready(sub {
        delete $self->{_refusing} unless $connection->response_started;
    });
    return $self->_admission_result($refusal, 'refusal');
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

# Outbound flow-control introspection (delegates to the pagi.transport handle)
sub buffered_amount {
    my $self = shift;
    my $t = $self->transport;
    return 0 unless $t;
    return $t->buffered_amount;
}

sub high_water_mark {
    my $self = shift;
    my $t = $self->transport;
    return undef unless $t && $t->can('high_water_mark');
    return $t->high_water_mark;
}

sub low_water_mark {
    my $self = shift;
    my $t = $self->transport;
    return undef unless $t && $t->can('low_water_mark');
    return $t->low_water_mark;
}

sub on_high_water {
    my ($self, $cb) = @_;
    my $t = $self->transport;
    $t->on_high_water($cb) if $t && $t->can('on_high_water');
    return $self;
}

sub on_drain {
    my ($self, $cb) = @_;
    my $t = $self->transport;
    $t->on_drain($cb) if $t && $t->can('on_drain');
    return $self;
}

sub is_writable {
    my $self = shift;
    my $t = $self->transport;
    return 1 unless $t;
    my $high = $self->high_water_mark;
    return 1 unless defined $high;
    return $t->buffered_amount < $high ? 1 : 0;
}

sub _release_callbacks {
    my ($self) = @_;
    $self->{_on_error} = [];
    return;
}

# Register callback to run on errors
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
            my $r = $cb->($self->_error_callback_args($error));
            if (blessed($r) && $r->isa('Future')) {
                await $r;
            }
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

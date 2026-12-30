package PAGI::Test::_Drive;

use strict;
use warnings;
use Future;
use Future::Ready qw(select_ready);
use Time::HiRes ();
use PAGI::Test::ConnectionState ();

# Internal to PAGI's in-process test client. Not public API.

# How long the test client waits for an application that is waiting on real
# I/O before giving up, in seconds.
our $TIMEOUT = 5;

# A blocking get drives the timer's loop even when the application uses
# another loop. Leave the application Future and its outcome to the caller.
sub drive {
    my ($future, $seconds) = @_;
    return 1 if $future->is_ready;
    return 0 unless eval { require Future::IO; 1 };

    my @ready = select_ready($future, timeout => Future::IO->sleep($seconds))->get;
    return @ready ? 1 : 0;
}

# The transport may have ended while its application still has cleanup to
# do. Drive that cleanup at the test boundary, leaving any wait the test
# itself controls intact. A manual WebSocket Close may still be in progress.
sub drain_cleanup {
    my ($session) = @_;
    return unless $session->is_closed;
    $session->{scope}{'pagi.connection'}->_deliver_notifications;
    return drive($session->{app_future}, $TIMEOUT);
}

# The test client must never settle a late send within the call.
sub next_turn {
    require Future::IO;
    return Future::IO->sleep(0);
}

# A send racing a WebSocket peer Close may still be pending when the
# transport fails. The recorded outcome at settlement covers both cases.
sub send_after_close {
    my ($connection) = @_;
    return next_turn()->then(sub {
        my $reason = $connection->disconnect_reason;
        return Future->done unless defined $reason;
        return Future->fail(PAGI::Test::ConnectionState::_disconnect_failure($reason));
    });
}

# At the dispatch boundary only an ordinary departure on this exchange
# is quiet. Let Future rethrow the original exception with all details.
sub app_failure {
    my ($app, $connection) = @_;
    return undef unless $app->is_failed;
    my (undef, $category, $reason) = $app->failure;
    # A failing comparison of application-supplied metadata cannot establish
    # a disconnect. Keep the original failure in that case.
    local $@;
    return undef if ($connection->disconnect_reason // '') eq 'client_closed' && eval {
        ($category // '') eq 'pagi.disconnected' && ($reason // '') eq 'client_closed';
    };
    eval { $app->get };
    return $@;
}

# A sentence for a timeout message, or '' when Future::IO runs on a real
# event loop. With Future::IO bound to none, an application that waits on a
# loop of its own can never progress, and the binding is the application's to
# supply (PAGI::Test::Client, TESTING AN APPLICATION THAT COMMITS TO AN EVENT
# LOOP). Future::IO keeps its implementation in $Future::IO::IMPL: unset until
# one is chosen, its own minimal loop once it is first used without one.
sub loop_hint {
    no warnings 'once';
    my $impl = $Future::IO::IMPL;
    return '' if defined $impl && $impl ne 'Future::IO::_DefaultImpl';
    return ' If the application waits on an event loop of its own, bind'
        . ' Future::IO to that loop in the test; see PAGI::Test::Client,'
        . ' "TESTING AN APPLICATION THAT COMMITS TO AN EVENT LOOP".';
}

# Waits for an answer from $attempt, driving the event loop in between.
# $attempt returns a one-element list to answer (the element may be undef)
# or the empty list to keep waiting. Returns the answer, or the empty list
# once $seconds have passed. While it waits, $owner->{_arrival} holds a
# Future that the owner resolves (signal_arrival) whenever its state
# changes, so each new arrival is looked at as soon as it lands.
sub wait_for {
    my ($owner, $seconds, $attempt) = @_;
    my $deadline = Time::HiRes::time() + $seconds;
    while (1) {
        my @answer = $attempt->();
        return $answer[0] if @answer;
        my $remaining = $deadline - Time::HiRes::time();
        return if $remaining <= 0;
        my $arrival = $owner->{_arrival} = Future->new;
        my $arrived = drive($arrival, $remaining);
        delete $owner->{_arrival};
        return unless $arrived;
    }
}

# Resolves $owner's pending arrival, if any.
sub signal_arrival {
    my ($owner) = @_;
    my $arrival = delete $owner->{_arrival} or return;
    $arrival->done unless $arrival->is_ready;
    return;
}

1;

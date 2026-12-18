package Future::Interest;

use v5.24;
use warnings;
use Future 0.49;
use Hash::Util::FieldHash qw(fieldhash id id_2obj);

# Experimental. Each consumer owns its signal and borrows the work.
sub new {
    my ($class, %args) = @_;
    my $stop = Future->new;
    _listen($args{until}, $stop, 1) if defined $args{until};
    return bless { stop => $stop }, $class;
}

sub withdraw {
    my ($self) = @_;
    my $stop = $self->{stop};
    $stop->done unless $stop->is_ready;
    return;
}

# Query the original view. The consumer may have withdrawn later.
sub was_withdrawn {
    my ($class, $view) = @_;
    return !!$view->udata('Future::Interest/withdrawn');
}

sub observe {
    my ($self, $work) = @_;
    my $view = $work->new;
    _listen($self->{stop}, $view, 1);
    _listen($work, $view, 0) unless $view->is_ready;
    return $view;
}

# One callback per pending input across all consumers. A field hash drops
# an entry automatically when the object used as its key is destroyed.
fieldhash my %pending;
my $serial = 0;

sub _listen {
    my ($input, $view, $signal) = @_;
    return _deliver($input, $view, $signal) if $input->is_ready;
    my $listeners = $pending{$input};
    unless ($listeners) {
        $listeners = $pending{$input} = fieldhash my %views;
        $input->on_ready(\&_notify);
    }
    $listeners->{$view} = { order => ++$serial, signal => $signal };

    # Keep the input alive while waiting. Capturing the view itself here
    # would keep a discarded view alive.
    my $key = id($view);
    $view->on_ready(sub {
        delete $listeners->{$key};
        undef $input;
    });
}

sub _notify {
    my ($input) = @_;
    my $listeners = delete $pending{$input};
    # A resumed viewer can synchronously withdraw another viewer.
    my @ids = sort { $listeners->{$a}{order} <=> $listeners->{$b}{order} } keys %$listeners;
    for my $id (@ids) {
        my $entry = delete $listeners->{$id} or next;
        my $view = id_2obj($id) or next;
        next if $view->is_ready || $view->is_cancelled;
        eval { _deliver($input, $view, $entry->{signal}); 1 }
            or warn "Observer callback died: $@";
    }
}

sub _deliver {
    my ($input, $view, $signal) = @_;
    return $view->fail($input->failure) if $input->is_failed;
    return $view->fail(($signal ? 'End signal' : 'Operation') . " cancelled upstream\n")
        if $input->is_cancelled;
    return $view->done($input->get) unless $signal;
    # Mark first. done can resume the waiting caller immediately.
    $view->set_udata('Future::Interest/withdrawn', 1);
    return $view->done;
}

1;

=head1 NAME

Future::Interest - Let one viewer stop waiting for shared work

=head1 SYNOPSIS

    use Future::Interest;

    my $display = Future::Interest->new(until => $conn->end_future);
    my $view = $display->observe($reports->current);
    my @rows = await $view;

    return if $display->was_withdrawn($view);
    return unless $conn->is_connected;
    await $show_rows->(@rows);

=head1 DESCRIPTION

Two tabs are waiting for the same report. One closes. Its handler can
return immediately while the other tab receives the report when it is
ready. The service that started the work keeps its Future and handles
its result or failure even if both tabs leave.

This experimental module comes with PAGI-Tools. It works with ordinary
Futures. For a complete example see F<examples/report-room/app.pl>.

=head1 METHODS

=head2 new

    my $display = Future::Interest->new;
    my $display = Future::Interest->new(until => $end);

One object groups the waits of one consumer. When the optional signal
succeeds, the consumer withdraws. Reuse the same signal when replacing
a display in a long-lived session. Each pending input gets one callback
across all its viewers.

=head2 observe

    my $view = $display->observe($work);

Returns a fresh Future. Keep it or await it. The first notification to
reach this view wins. Work supplies its full list of results. Withdrawal
supplies an empty list. If both inputs are ready at entry, the signal
wins. A failure on either input propagates. Upstream cancellation fails
the view. Cancelling or dropping a view leaves both inputs and other
views alone.

A view can release a waiting caller while work continues. Await your
own required writes, sends, receives and cleanup directly. To wake a
reader that might otherwise wait forever, arrange for the owner of
that subscription to stop it.

=head2 withdraw

    $display->withdraw;

Releases all pending views of this consumer. Repeated calls are harmless.
Later calls to C<observe> on this object return withdrawn views. Create
another object for a new search. A waiting caller may resume inside
C<withdraw>.

=head2 was_withdrawn

    return if $display->was_withdrawn($view);

Pass the original Future returned by C<observe>. True means this wait
ended through withdrawal. A successful search with zero matches stays
successful even if the viewer leaves later. Check whether the viewer
is still connected separately before sending.

=cut

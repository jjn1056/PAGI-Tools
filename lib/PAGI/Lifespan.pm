package PAGI::Lifespan;

use v5.24;
use warnings;
use Future ();
use Future::AsyncAwait;
use PAGI::Utils ();

sub wrap {
    my ($class, $app, %hooks) = @_;
    $app = PAGI::Utils::to_app($app);
    return sub {
        my ($scope, $receive, $send) = @_;
        return $app->(@_) unless $scope->{type} eq 'lifespan';
        return _run($scope->{state}, $receive, $send, \%hooks);
    };
}

async sub _run {
    my ($state, $receive, $send, $hooks) = @_;
    my $phase = 'startup';
    while (1) {
        my $event = await $receive->();
        next unless $event->{type} eq "lifespan.$phase";
        if (my $hook = $hooks->{$phase}) {
            my $ok = eval {
                my $work = Future->wrap(scalar $hook->($state));
                # Cancellation of a hook must also give the server an answer.
                await Future->wait_all($work);
                die "Lifespan $phase callback was cancelled\n" if $work->is_cancelled;
                $work->get;
                1;
            };
            unless ($ok) {
                my $message = "$@";
                await $send->({type => "lifespan.$phase.failed", message => $message});
                return;
            }
        }
        await $send->({type => "lifespan.$phase.complete"});
        return if $phase eq 'shutdown';
        $phase = 'shutdown';
    }
}

1;

__END__

=head1 NAME

PAGI::Lifespan - Set up and release resources for a PAGI worker

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::HTTPConnection;
    use PAGI::Lifespan;
    use PAGI::Response::Text;

    my $uptime = async sub ($scope, $receive, $send) {
        my $conn = PAGI::HTTPConnection->new(scope => $scope);
        my $seconds = time - $conn->state->get('started_at');
        await PAGI::Response::Text->new(content => "$seconds seconds\n")
            ->call($scope, $receive, $send);
    };

    PAGI::Lifespan->wrap($uptime, startup => sub ($state) {
        die "This app needs lifespan state\n" unless defined $state;
        $state->{started_at} = time;
    });

Save the application as F<uptime.pl> and run C<pagi-server --app uptime.pl>.
A GET to C<http://localhost:5000/> shows how long the worker has been running.

=head1 DESCRIPTION

Wrap the application once, at its entry point. The wrapper answers the
lifespan scope. HTTP, WebSocket and SSE scopes go straight to the
application. A framework with its own lifespan handler can call its
components' startup and shutdown routines there.

=head2 wrap($app, startup => $start, shutdown => $stop)

Accepts an app object with C<to_app> or a PAGI code reference and returns a
PAGI code reference. Both callbacks are optional. Each can do synchronous
work or return a Future. The server receives the phase's completion event
after the callback finishes. An exception, a failed Future or a cancelled
callback sends the corresponding failure event. If startup fails partway,
the startup callback owns cleanup of the resources it already acquired.

Both callbacks receive the same mutable C<$state> hash when the server
supports lifespan state. Put a shared resource there during startup. The
server takes a shallow copy for each request, so handlers can use the
resource through C<< $req->state->get('db') >>, C<< $ws->state >> or
C<< $sse->state >>. When the server omits state, the callbacks receive
C<undef>. A callback that requires request-visible state can fail startup
as in the synopsis.

Shutdown runs when the server delivers C<lifespan.shutdown>, after it has
drained active application calls within its shutdown deadline. Each worker
runs its own lifespan. F<examples/lifespan/audit.pl> opens one file per
worker, records WebSocket disconnects, and closes the file on shutdown.

=head1 SEE ALSO

L<PAGI::Spec::Lifespan>, L<PAGI::State>, L<PAGI::Test::Client>

=cut

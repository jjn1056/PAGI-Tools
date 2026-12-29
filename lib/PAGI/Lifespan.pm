package PAGI::Lifespan;

use v5.24;
use warnings;
use Future ();
use Future::AsyncAwait;
use PAGI::Exception::_Diagnostic ();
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

async sub _run_hook {
    my ($label, $hook, @args) = @_;
    my $ok = eval {
        my $work = Future->wrap(scalar $hook->(@args));
        # A cancelled hook must still give the server an answer.
        await Future->wait_all($work);
        die "Lifespan $label callback was cancelled\n" if $work->is_cancelled;
        $work->get;
        1;
    };
    return undef if $ok;
    my $error = $@;
    return PAGI::Exception::_Diagnostic::text($error);
}

async sub _run_cleanup {
    my ($cleanup) = @_;
    my @errors;
    while (@$cleanup) {
        my $error = await _run_hook('cleanup', pop @$cleanup);
        push @errors, "cleanup failed: $error" if defined $error;
    }
    return \@errors;
}

async sub _run {
    my ($state, $receive, $send, $hooks) = @_;
    my @cleanup;
    my $defer = sub { push @cleanup, $_[0]; return };
    my $cleanup_errors;
    my $ok = eval {
        my $phase = 'startup';
        while (1) {
            my $event = await $receive->();
            next unless $event->{type} eq "lifespan.$phase";

            my @errors;
            if (my $hook = $hooks->{$phase}) {
                my @args = $phase eq 'startup' ? ($state, $defer) : ($state);
                my $error = await _run_hook($phase, $hook, @args);
                push @errors, $error if defined $error;
            }
            if (@errors || $phase eq 'shutdown') {
                $cleanup_errors = await _run_cleanup(\@cleanup);
                push @errors, @$cleanup_errors;
            }
            if (@errors) {
                my $message = @errors == 1 ? $errors[0] : join "\n", map { s/\n\z//r } @errors;
                await $send->({type => "lifespan.$phase.failed", message => $message});
                last;
            }
            await $send->({type => "lifespan.$phase.complete"});
            last if $phase eq 'shutdown';
            $phase = 'shutdown';
        }
        1;
    };
    unless ($ok) {
        my $error = $@;
        # Sending the failure event can itself fail after the stack has drained.
        $cleanup_errors //= await _run_cleanup(\@cleanup);
        eval { warn $_ } for @$cleanup_errors;
        die $error;
    }
    return;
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

    PAGI::Lifespan->wrap($uptime, startup => sub ($state, $) {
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
PAGI code reference. Both callbacks are optional.

Startup receives two arguments. If you use signatures and need only
the state, write C<sub ($state, $) { ... }> as in the synopsis.
C<my ($state) = @_> also works. When forwarding arguments to another
routine, pass only the arguments it expects.

During C<startup($state, $defer)>, register cleanup as soon as you acquire
each resource. C<< $defer->($cleanup) >> records the callback immediately
and returns nothing. Use it only during startup. Keeping it in request
state and registering work on each request can hold resources for the
life of the worker.

On a normal shutdown, C<shutdown($state)> runs first. Use it for work
that needs the running application, such as flushing an audit buffer.
The wrapper then calls each cleanup with no arguments, in reverse order,
waiting for each to finish before starting the next. Register the same
callback twice and it runs twice.

If startup fails, the wrapper skips the shutdown hook and runs every
cleanup registered so far. A factory that fails before returning a
resource must release anything it acquired internally.

All three kinds of callback can finish synchronously or return a Future.
Successful return values are ignored. Check operations that signal failure
with a false value, for example C<close $fh or die "close audit: $!">.
An exception, a failed Future or an independently cancelled callback
Future fails the phase. The wrapper still attempts every remaining
cleanup before sending one result to the server. The failure message
lists the hook error first, followed by each C<cleanup failed: > message
in the order the errors occurred. If an exception cannot be converted
to a string, its entry reads C<[unprintable ClassName]>. A failed startup
still sends C<lifespan.startup.failed>, so a server in auto mode knows
to stop.

Both callbacks receive the same mutable C<$state> hash when the server
supports lifespan state. Put a shared resource there during startup. The
server takes a shallow copy for each request, so handlers can use the
resource through C<< $req->state->get('db') >>, C<< $ws->state >> or
C<< $sse->state >>. When the server omits state, the callbacks receive
C<undef>. A private resource can still register cleanup by capturing it in
a closure. If requests need the resource, check for state before opening it.
Assigning through an undefined lexical C<$state> can create a local hash
the server never sees.

Shutdown runs when the server delivers C<lifespan.shutdown>, after it has
drained active application calls within its shutdown deadline. Each worker
runs its own lifespan. F<examples/lifespan/audit.pl> opens one file per
worker, records WebSocket disconnects, and closes the file on shutdown.

If C<$send> or C<$receive> fails, the wrapper runs any remaining cleanup
and propagates the channel error. It warns about cleanup failures, including
ones it tried to report in a failure event that could not be sent. Middleware
may already have forwarded the event, so the wrapper never retries it
or calls the shutdown hook on its own. Process termination, cancellation
of the lifespan Future or an expired server deadline can interrupt cleanup.

=head1 COOKBOOK

=head2 Open a database pool and connect to Redis

Here the application supplies two asynchronous factories. Each resource's
C<close> method returns a Future.

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Lifespan;

    PAGI::Lifespan->wrap($app,
        startup => async sub ($state, $defer) {
            die "This app needs lifespan state\n" unless defined $state;

            my $db = await create_pool();
            $defer->(sub { $db->close });

            my $redis = await connect_redis();
            $defer->(sub { $redis->close });

            $state->{db}    = $db;
            $state->{redis} = $redis;
        },
    );

If Redis fails to connect, the worker waits for the pool to close before
reporting the failure. If both connections succeed, it keeps them until
shutdown, then closes Redis first. Capture each resource directly so the
callback closes the right object even if the application replaces a state
entry.

=head2 Compose application components

Wrap the root application once. Only the outermost wrapper receives
lifespan events. Pass the same C<$state> and C<$defer> to each component
in dependency order. Here the framework supplies the three objects.

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Lifespan;

    PAGI::Lifespan->wrap($app,
        startup => async sub ($state, $defer) {
            die "This app needs lifespan state\n" unless defined $state;
            await $database->initialize($state, $defer);
            await $cache->initialize($state, $defer);
            await $mailer->initialize($state, $defer);
        },
    );

Each component knows how to release what it opens. For example, the
database component can register its own cleanup.

    async sub initialize ($self, $state, $defer) {
        my $pool = await $self->connect;
        $defer->(sub { $pool->close });
        $state->{db} = $pool;
    }

If the mailer fails before acquiring anything, the cache closes first
and can still use the database. The framework needs no separate list
of shutdown methods. C<initialize> is an application convention.

=head2 Refresh a cache once per worker

Warm the cache before serving requests. Start one refresh loop per
lifespan and keep its Future in a cleanup closure. Here the application
supplies C<open_cache> and the cache's C<refresh> and C<close> methods
return Futures.

    use v5.40;
    use Future;
    use Future::AsyncAwait;
    use Future::IO;
    use PAGI::Lifespan;
    use PAGI::Utils qw(elapsed);

    async sub refresh_cache ($cache, $stop) {
        while (await elapsed(sub { Future::IO->sleep(60) }, until => $stop)) {
            await $cache->refresh;
        }
    }

    PAGI::Lifespan->wrap($app,
        startup => async sub ($state, $defer) {
            die "This app needs lifespan state\n" unless defined $state;
            my $cache = await open_cache();
            $defer->(sub { $cache->close });
            await $cache->refresh;
            $state->{cache} = $cache;

            my $stop = Future->new;
            my $loop = refresh_cache($cache, $stop);
            $defer->(sub {
                $stop->done;
                return $loop;
            });
            $loop->on_fail(sub ($message, @) { warn "Cache refresh stopped: $message\n" });
            return;
        },
    );

Startup awaits only the first refresh. The bare C<return> makes that
boundary clear. A synchronous startup hook that returns C<$loop> directly
would keep the server waiting for the loop to end.

Cleanup runs in reverse order. The second registration wakes an idle
timer or lets a refresh in progress finish. Returning C<$loop> makes
lifespan wait for it before closing the cache. Give the refresh itself
a deadline that fits the server's shutdown budget.

A failed initial refresh fails startup and closes the cache. A later
failure stops the loop and logs the problem immediately. In this example
the worker keeps serving the last successful data. Cleanup still sees
the failed Future and reports the failure after attempting the close.

=head1 SEE ALSO

L<PAGI::Spec::Lifespan>, L<PAGI::State>, L<PAGI::Test::Client>

=cut

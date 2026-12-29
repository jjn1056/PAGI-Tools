use v5.24;
use warnings;
use Test2::V0;
use Test::Lib;
use PAGITest::BrokenException ();
use Future;
use Scalar::Util qw(refaddr);
use PAGI::Lifespan;
use PAGI::Test::Client;

sub stages {
    my ($app, $scope, @events) = @_;
    my @sent;
    my $run = $app->($scope, sub {
        die "unexpected lifespan read\n" unless @events;
        return Future->done({type => 'lifespan.' . shift @events});
    }, sub { push @sent, $_[0]; Future->done });
    return ($run, \@sent);
}

subtest 'awaits each hook and acknowledges each phase once' => sub {
    my ($start, $stop) = (Future->new, Future->new);
    my (@calls, @states);
    my $app = PAGI::Lifespan->wrap(sub { die 'lifespan reached the endpoint' },
        startup => sub { push @calls, 'startup'; push @states, shift; $start },
        shutdown => sub { push @calls, 'shutdown'; push @states, shift; $stop },
    );
    my $scope = {type => 'lifespan', state => {}};
    my ($run, $sent) = stages($app, $scope, qw(startup startup shutdown));
    is \@calls, ['startup'];
    is $sent, [];
    $start->done;
    is \@calls, [qw(startup shutdown)];
    is [map { refaddr($_) } @states], [(refaddr($scope->{state})) x 2];
    is $sent, [{type => 'lifespan.startup.complete'}];
    ok !$run->is_ready;
    $stop->done;
    ok $run->is_done;
    is $sent, [map { +{type => "lifespan.$_.complete"} } qw(startup shutdown)];
};

subtest 'shutdown runs before serial cleanup' => sub {
    my ($flush, $cache_closed, $db_closed) = map { Future->new } 1 .. 3;
    my (@trace, @arity);
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
        startup => sub {
            my ($state, $defer) = @_;
            push @trace, 'startup';
            push @arity, scalar @_;
            my @result = $defer->(sub {
                push @trace, 'db';
                push @arity, scalar @_;
                return $db_closed;
            });
            is \@result, [], 'registration returns nothing';
            $defer->(sub { push @trace, 'cache'; push @arity, scalar @_; return $cache_closed });
        },
        shutdown => sub { push @trace, 'shutdown'; push @arity, scalar @_; return $flush },
    );
    my ($run, $sent) = stages($app, {type => 'lifespan', state => {}}, qw(startup startup shutdown));
    is \@trace, [qw(startup shutdown)];
    $flush->done;
    is \@trace, [qw(startup shutdown cache)];
    $cache_closed->done;
    is \@trace, [qw(startup shutdown cache db)];
    is $sent, [{type => 'lifespan.startup.complete'}];
    ok !$run->is_ready;
    $db_closed->done;
    ok $run->is_done;
    is \@arity, [2, 1, 0, 0];
    is [map { $_->{type} } @$sent], [qw(lifespan.startup.complete lifespan.shutdown.complete)];
};

subtest 'each registration runs even without state or a shutdown hook' => sub {
    my $scope = {type => 'lifespan'};
    my $calls = 0;
    my $close = sub { ++$calls; return 0 };
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, startup => sub {
        my ($state, $defer) = @_;
        is $state, undef;
        $defer->($close);
        $defer->($close);
    });
    my ($run, $sent) = stages($app, $scope, qw(startup shutdown));
    is $calls, 2;
    ok !exists $scope->{state};
    is $sent->[-1]{type}, 'lifespan.shutdown.complete';
};

subtest 'two overlapping lifespans share a wrapper and keep their own state' => sub {
    my $next = 0;
    my @closed;
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
        startup => sub {
            my ($state, $defer) = @_;
            my $id = $state->{id} = ++$next;
            $defer->(sub { push @closed, $id });
        },
    );
    my ($a, $b) = map { PAGI::Test::Client->new(app => $app, lifespan => 1) } 1..2;
    $a->start;
    $b->start;
    is [$a->state->{id}, $b->state->{id}], [1, 2];
    $a->stop;
    is \@closed, [1];
    $b->stop;
    is \@closed, [1, 2];
};

subtest 'state is optional, including when there are no hooks' => sub {
    my $scope = {type => 'lifespan'};
    my @states;
    for my $hooks ({}, {startup => sub { push @states, shift }, shutdown => sub { push @states, shift }}) {
        my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, %$hooks);
        my ($run, $sent) = stages($app, $scope, qw(startup shutdown));
        ok $run->is_done;
        is $sent, [map { +{type => "lifespan.$_.complete"} } qw(startup shutdown)];
    }
    is \@states, [undef, undef];
    ok !exists $scope->{state};
};

subtest 'hook exceptions, failures and independent cancellation reach the server' => sub {
    for my $phase (qw(startup shutdown)) {
        for my $mode (qw(die fail cancel)) {
            my $gate = Future->new;
            my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
                $phase => sub { die "hook error\n" if $mode eq 'die'; return $gate });
            my @events = $phase eq 'startup' ? ('startup') : qw(startup shutdown);
            my ($run, $sent) = stages($app, {type => 'lifespan', state => {}}, @events);
            $gate->fail("hook error\n") if $mode eq 'fail';
            $gate->cancel if $mode eq 'cancel';
            my $message = $mode eq 'cancel' ? "Lifespan $phase callback was cancelled\n" : "hook error\n";
            ok $run->is_done, "$phase $mode reported";
            is $sent->[-1], {type => "lifespan.$phase.failed", message => $message};
            is scalar @$sent, scalar @events;
        }
    }
};

subtest 'failed startup waits for acquired resources' => sub {
    for my $mode (qw(die fail cancel)) {
        my ($redis, $db_closed) = (Future->new, Future->new);
        my @trace;
        my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
            startup => sub {
                my ($state, $defer) = @_;
                push @trace, 'open_db';
                $defer->(sub { push @trace, 'close_db'; return $db_closed });
                push @trace, 'open_redis';
                die "redis offline\n" if $mode eq 'die';
                return $redis;
            },
            shutdown => sub { push @trace, 'shutdown' },
        );
        my ($run, $sent) = stages($app, {type => 'lifespan'}, 'startup');
        $redis->fail("redis offline\n") if $mode eq 'fail';
        $redis->cancel if $mode eq 'cancel';
        is \@trace, [qw(open_db open_redis close_db)], "$mode unwinds partial startup";
        is $sent, [];
        ok !$run->is_ready;
        $db_closed->done;
        my $message = $mode eq 'cancel' ? "Lifespan startup callback was cancelled\n" : "redis offline\n";
        is $sent, [{type => 'lifespan.startup.failed', message => $message}];
        ok $run->is_done;
        is \@trace, [qw(open_db open_redis close_db)], 'no shutdown after failed startup';
    }
};

subtest 'startup fails once after every deferred close' => sub {
    my $marker = '[unprintable Local::DatabaseError]';
    for my $close_fails (0, 1) {
        my @trace;
        my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, startup => sub {
            my ($state, $defer) = @_;
            $defer->(sub { push @trace, 'db' });
            $defer->(sub {
                push @trace, 'cache';
                die Local::DatabaseError->new if $close_fails;
            });
            die Local::DatabaseError->new;
        });
        my ($run, $sent) = stages($app, {type => 'lifespan', state => {}}, 'startup');
        ok $run->is_done;
        is \@trace, [qw(cache db)];
        my $message = $close_fails ? "$marker\ncleanup failed: $marker" : $marker;
        is $sent, [{type => 'lifespan.startup.failed', message => $message}];
    }
};

subtest 'cleanup continues after errors' => sub {
    my ($pending, $db_closed) = (Future->new, Future->new);
    my $db_closes = 0;
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
        startup => sub {
            my ($state, $defer) = @_;
            $defer->(sub { ++$db_closes; return $db_closed });
            $defer->(sub { $pending });
            $defer->(sub { Future->fail("cache\n") });
            $defer->(sub { die "audit\n" });
        },
        shutdown => sub { die "flush\n" },
    );
    my ($run, $sent) = stages($app, {type => 'lifespan'}, qw(startup shutdown));
    is $db_closes, 0;
    $pending->cancel;
    is $db_closes, 1;
    is $sent, [{type => 'lifespan.startup.complete'}];
    $db_closed->done;
    ok $run->is_done;
    is scalar @$sent, 2;
    is $sent->[-1]{type}, 'lifespan.shutdown.failed';
    is [split /\n/, $sent->[-1]{message}], [
        'flush', 'cleanup failed: audit', 'cleanup failed: cache',
        'cleanup failed: Lifespan cleanup callback was cancelled',
    ];
};

subtest 'a failed close is reported with the startup error' => sub {
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, startup => sub {
        my ($state, $defer) = @_;
        $defer->(sub { die "db close\n" });
        die "redis offline\n";
    });
    my ($run, $sent) = stages($app, {type => 'lifespan'}, 'startup');
    ok $run->is_done;
    is $sent, [{type => 'lifespan.startup.failed', message => "redis offline\ncleanup failed: db close"}];
};

subtest 'channel failure drains once and stays primary' => sub {
    for my $channel (qw(send receive)) {
        my $close = Future->new;
        my ($started, $closes, $shutdown_calls) = (0, 0, 0);
        my @sent;
        my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
            startup => sub {
                my ($state, $defer) = @_;
                $defer->(sub { ++$closes; return $close });
            },
            shutdown => sub { ++$shutdown_calls },
        );
        my $run = $app->({type => 'lifespan'}, sub {
            die "receive failed\n" if $started++;
            return Future->done({type => 'lifespan.startup'});
        }, sub {
            push @sent, $_[0]{type};
            return Future->fail("metrics failed\n", 'metrics', 42) if $channel eq 'send';
            return Future->done;
        });
        is $closes, 1, "$channel failure started cleanup";
        ok !$run->is_ready;
        my $warnings = warnings { $close->fail("db close\n") };
        like $warnings, [match qr/cleanup failed: db close/];
        if ($channel eq 'send') {
            is [$run->failure], ["metrics failed\n", 'metrics', 42];
        } else {
            is scalar $run->failure, "receive failed\n";
        }
        is \@sent, ['lifespan.startup.complete'];
        is $shutdown_calls, 0;
        is $closes, 1;
    }
};

subtest 'failed delivery after cleanup does not repeat it' => sub {
    for my $phase (qw(startup shutdown)) {
        my @events = qw(lifespan.startup lifespan.shutdown);
        my @sent;
        my $closes = 0;
        my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, startup => sub {
            my ($state, $defer) = @_;
            $defer->(sub { ++$closes });
            die "startup failed\n" if $phase eq 'startup';
        });
        my $run = $app->({type => 'lifespan'}, sub { Future->done({type => shift @events}) }, sub {
            push @sent, $_[0]{type};
            die "send failed\n" if $_[0]{type} ne 'lifespan.startup.complete';
            return Future->done;
        });
        is scalar $run->failure, "send failed\n";
        is $closes, 1;
        is \@sent, $phase eq 'startup' ? ['lifespan.startup.failed']
            : [qw(lifespan.startup.complete lifespan.shutdown.complete)];
    }
};

subtest 'a failed send cannot lose the errors from an earlier close' => sub {
    for my $phase (qw(startup shutdown)) {
        my $delivery = Future->new;
        my @events = qw(lifespan.startup lifespan.shutdown);
        my $closes = 0;
        my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, startup => sub {
            my ($state, $defer) = @_;
            $defer->(sub { ++$closes; die "disk full\n" });
            die "startup failed\n" if $phase eq 'startup';
        });
        my $run = $app->({type => 'lifespan'}, sub { Future->done({type => shift @events}) }, sub {
            return Future->done if $_[0]{type} eq 'lifespan.startup.complete';
            is $_[0]{type}, "lifespan.$phase.failed";
            return $delivery;
        });
        ok !$run->is_ready;
        is warnings { $delivery->fail("send failed\n", 'channel', 42) }, ["cleanup failed: disk full\n"];
        is [$run->failure], ["send failed\n", 'channel', 42];
        is $closes, 1;
    }
};

subtest 'a failing logger cannot replace the channel failure' => sub {
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' }, startup => sub {
        my ($state, $defer) = @_;
        $defer->(sub { die "disk full\n" });
    });
    my @logged;
    local $SIG{__WARN__} = sub { push @logged, shift; die "logger offline\n" };
    my $run = $app->({type => 'lifespan'}, sub { Future->done({type => 'lifespan.startup'}) },
        sub { Future->fail("send failed\n", 'channel', 42) });
    is \@logged, ["cleanup failed: disk full\n"];
    is [$run->failure], ["send failed\n", 'channel', 42];
};

subtest 'the metrics example needs request-visible state at startup' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    my $app = do './examples/app/connection-state.pl' or die $@ || $!;
    my ($run, $sent) = stages($app, {type => 'lifespan'}, qw(startup shutdown));
    is $sent, [{type => 'lifespan.startup.failed', message => "This app needs lifespan state\n"}];
    ok $run->is_done;
};

subtest 'ordinary scopes, channels and results pass straight through' => sub {
    my (@args, $result);
    my $app = PAGI::Lifespan->wrap(sub { @args = @_; return $result });
    for my $type (qw(http websocket sse)) {
        my $scope = {type => $type};
        my ($receive, $send) = (sub {}, sub {});
        $result = Future->done;
        is refaddr($app->($scope, $receive, $send)), refaddr($result);
        is [map { refaddr($_) } @args], [map { refaddr($_) } ($scope, $receive, $send)];
        ok !exists $scope->{state};
    }
};
done_testing;

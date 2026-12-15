use v5.24;
use warnings;
use Test2::V0;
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

subtest 'two overlapping lifespans share a wrapper and keep their own state' => sub {
    my $next = 0;
    my @closed;
    my $app = PAGI::Lifespan->wrap(sub { die 'unexpected request' },
        startup => sub { $_[0]{id} = ++$next },
        shutdown => sub { push @closed, $_[0]{id}; return },
    );
    my ($a, $b) = map { PAGI::Test::Client->new(app => $app, lifespan => 1) } 1..2;
    $a->start;
    $b->start;
    is [$a->state->{id}, $b->state->{id}], [1, 2];
    $a->stop;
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

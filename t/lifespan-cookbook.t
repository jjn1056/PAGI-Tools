use strict;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use PAGI::Lifespan;

plan skip_all => 'POD recipes use signatures on Perl 5.40' if $] < 5.040;

# Run the application from each recipe with the services supplied below.
open my $fh, '<', $INC{'PAGI/Lifespan.pm'} or die $!;
my $pod = do { local $/; <$fh> };
sub recipe {
    my ($heading) = @_;
    my ($section) = $pod =~ /^=head2 \Q$heading\E\n(.*?)(?=^=head)/ms;
    my ($code) = ($section // '') =~ /^(    .*?^    \);)/ms;
    die "Missing application in $heading\n" unless $code;
    return $code;
}

my $app = sub { die 'unexpected request' };
sub start_worker {
    my ($worker, $state) = @_;
    my $shutdown = Future->new;
    my @incoming = (Future->done({type => 'lifespan.startup'}), $shutdown);
    my @sent;
    my $run = $worker->({type => 'lifespan', state => $state},
        sub { shift @incoming }, sub { push @sent, $_[0]; Future->done });
    return ($run, $shutdown, \@sent);
}

subtest 'cleanup owns the acquired resources even if state changes' => sub {
    my @closed;
    my $open = sub { Future->done(bless {name => shift, log => \@closed}, 'Local::Resource') };
    no warnings 'once';
    local *create_pool = sub { $open->('pool') };
    local *connect_redis = sub { $open->('redis') };
    my $worker = eval recipe('Open a database pool and connect to Redis') or die $@;
    my $state = {};
    my ($run, $shutdown, $sent) = start_worker($worker, $state);
    is $sent, [{type => 'lifespan.startup.complete'}];
    $state->{db} = undef;
    $shutdown->done({type => 'lifespan.shutdown'});
    is \@closed, [qw(redis pool)];
    is $sent->[-1]{type}, 'lifespan.shutdown.complete';
    ok $run->is_done;
};

sub Local::Resource::close {
    my ($self) = @_;
    push @{$self->{log}}, $self->{name};
    return Future->done;
}

sub Local::Component::initialize { my $init = shift; $init->(@_) }

subtest 'components register releases across a suspended startup' => sub {
    my @closed;
    my $connected = Future->new;
    my $database = bless sub {
        my ($state, $defer) = @_;
        $state->{db_open} = 1;
        $defer->(sub { push @closed, 'db'; $state->{db_open} = 0 });
        return Future->done;
    }, 'Local::Component';
    my $cache = bless sub {
        my ($state, $defer) = @_;
        return $connected->then(sub {
            $defer->(sub {
                ok $state->{db_open}, 'cache can still use the database';
                push @closed, 'cache';
            });
            return Future->done;
        });
    }, 'Local::Component';
    my $mailer = bless sub { Future->fail("mailer offline\n") }, 'Local::Component';
    my $worker = eval recipe('Compose application components') or die $@;
    my ($run, $shutdown, $sent) = start_worker($worker, {});
    is $sent, [];
    $connected->done;
    is \@closed, [qw(cache db)];
    is $sent, [{type => 'lifespan.startup.failed', message => "mailer offline\n"}];
    ok $run->is_done;
};

my $worker_cache;
sub open_cache { Future->done($worker_cache) }
sub Local::Cache::refresh {
    my ($self) = @_;
    my $work = shift @{$self->{reads}};
    $work->on_done(sub { $self->{data} = shift });
    return $work;
}
sub Local::Cache::close { ++$_[0]{closes}; Future->done }

my $worker = eval recipe('Refresh a cache once per worker') or die $@;
for my $case (qw(idle refreshing warmup_failure refresh_failure)) {
    subtest "worker cache during $case" => sub {
        my @timers;
        no warnings 'redefine';
        local *Future::IO::sleep = sub { push @timers, Future->new; return $timers[-1] };
        my ($warm, $refresh) = (Future->new, Future->new);
        $worker_cache = bless {reads => [$warm, $refresh], closes => 0}, 'Local::Cache';
        my $state = {};
        my ($run, $shutdown, $sent) = start_worker($worker, $state);
        is $sent, [], 'waiting for warmup';
        if ($case eq 'warmup_failure') {
            $warm->fail("cache offline\n");
            is $sent, [{type => 'lifespan.startup.failed', message => "cache offline\n"}];
            is scalar @timers, 0;
        } else {
            $warm->done('initial data');
            is $sent, [{type => 'lifespan.startup.complete'}];
            ok !$run->is_ready;
            $timers[0]->done unless $case eq 'idle';
            if ($case eq 'refresh_failure') {
                my $warnings = warnings { $refresh->fail("refresh failed\n") };
                like $warnings, [match qr/Cache refresh stopped: refresh failed/];
                is $state->{cache}{data}, 'initial data';
            }
            $shutdown->done({type => 'lifespan.shutdown'});
            ok $timers[0]->is_cancelled, 'idle timer retired' if $case eq 'idle';
            if ($case eq 'refreshing') {
                ok !$refresh->is_ready;
                ok !$run->is_ready;
                is $worker_cache->{closes}, 0;
                $refresh->done('fresh data');
            }
            is scalar @timers, 1, 'no new timer after shutdown';
            if ($case eq 'refresh_failure') {
                is $sent->[-1]{type}, 'lifespan.shutdown.failed';
                like $sent->[-1]{message}, qr/cleanup failed: refresh failed/;
            } else {
                is $sent->[-1]{type}, 'lifespan.shutdown.complete';
            }
        }
        is $worker_cache->{closes}, 1;
        ok $run->is_done;
    };
}

done_testing;

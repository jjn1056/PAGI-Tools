use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use PAGI::Test::ConnectionState;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
my @jobs;
no warnings 'redefine';
local *Future::IO::sleep = sub { push @jobs, Future->new; return $jobs[-1] };
my $app = do './examples/response/shared-report.pl' or die $@ || $!;

sub viewer {
    my $conn = PAGI::Test::ConnectionState->new;
    my @sent;
    my $call = $app->({type => 'http', method => 'GET', 'pagi.connection' => $conn},
        sub { die 'unexpected receive' }, sub { push @sent, $_[0]; Future->done });
    return ($call, $conn, \@sent);
}

my ($a, $first, $gone) = viewer();
my ($b, $second, $sent) = viewer();
is scalar @jobs, 1;
$first->_mark_disconnected('client_closed');
ok $a->is_done && !$b->is_ready && !$jobs[0]->is_ready;
$jobs[0]->done;
ok $b->is_done;
is $gone, [];
is $sent->[-1]{body}, "Report 1 is ready\n";

my ($c, $last) = viewer();
$last->_mark_disconnected('client_closed');
ok $c->is_done && !$jobs[1]->is_ready;
is warnings { $jobs[1]->fail("offline\n") }, ["Report failed: offline\n"];

my ($d, $fourth) = viewer();
$fourth->_mark_disconnected('client_closed');
my @incoming = qw(lifespan.startup lifespan.shutdown);
my @sent;
my $shutdown = $app->({type => 'lifespan', state => {}},
    sub { Future->done({type => shift @incoming}) },
    sub { push @sent, $_[0]{type}; Future->done });
ok !$shutdown->is_ready, 'the worker still owns the last job';
$jobs[2]->done;
ok $shutdown->is_done;
is \@sent, [qw(lifespan.startup.complete lifespan.shutdown.complete)];
done_testing;

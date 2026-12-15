use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Test::Client;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
$SIG{ALRM} = sub { die "example test timed out\n" };
alarm 30;

use POSIX qw(WNOHANG);
plan skip_all => 'requires fork and pipes' if $^O eq 'MSWin32';
plan skip_all => 'process example needs the IO::Async backend'
    unless eval { require Future::IO::Impl::IOAsync; 1 };

my $app = do './examples/response/process-report.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my @log;
local $SIG{__WARN__} = sub { push @log, @_ };

like dies { $app->({type => 'lifespan'}, sub { die }, sub { die }) },
    qr/unsupported scope/, 'reject the server startup probe before reading a path';
is $client->get('/reports/not-a-command')->status, 404;
is \@log, [], 'no child for an unknown name';
my $unused = ProcessReport->new('ticker');
ok $unused->close('disconnected')->is_done;
is \@log, [], 'no child to reap before produce';

for my $name (qw(bulk ticker)) {
    my $outcome = $name eq 'bulk' ? 'finished' : 'disconnected';
    if ($name eq 'bulk') {
        my $res = $client->get('/reports/bulk');
        is $res->status, 200;
        is $res->content, join('', map { "row $_\n" } 1 .. 2000);
    } else {
        my $stream = $client->stream('/reports/ticker');
        like $stream->receive_chunk, qr/^tick 1\n/;
        $stream->close;
        ok $stream->is_closed;
    }
    is scalar @log, 1, 'one cleanup';
    my ($pid, $status) = (shift(@log) // '') =~ /^$name pid (\d+) reaped: $outcome, status (\d+)\n$/;
    ok $pid, "reaped $name" or next;
    if ($name eq 'bulk') { is $status, 0 } else { isnt $status, 0, 'ticker was stopped' }
    is waitpid($pid, WNOHANG), -1, 'child already reaped';
    ok $!{ECHILD};
}

alarm 0;
done_testing;

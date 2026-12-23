package Batch;
use v5.24;
use warnings;
use Future::AsyncAwait;

# The worker owns one batch. Each viewer borrows its result.
sub start {
    my ($id, $mode) = @_;
    my $state = { id => $id, mode => $mode, status => 'running', waiting => 0 };
    my $work = report($state);
    $work->on_fail(sub {
        $state->{status} = 'failed' if $state->{status} eq 'running';
        warn "Batch $id: $_[0]";
    });
    return { state => $state, work => $work };
}

async sub report {
    my ($state) = @_;
    my $result = await run_ledger($state->{mode});
    if ($result->{rolled_back}) {
        $state->{status} = 'rolled_back';
        die "Duplicate ticket, rolled back. Verified zero sales remain.\n";
    }
    my @rows = @{ $result->{rows} };
    $state->{status} = 'committed';
    $state->{matches} = scalar @rows;
    warn "Batch $state->{id}: committed, $state->{matches} matches\n";
    return @rows;
}

sub run_ledger {
    my ($mode) = @_;
    require Future::IO::Function;
    return Future::IO::Function->call_once(code => \&ledger, args => [$mode]);
}

# Only the child opens SQLite and sleeps between inserts.
sub ledger {
    my ($mode) = @_;
    alarm 20;
    require DBI;
    my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 });
    $db->do('CREATE TABLE sales (ticket INTEGER PRIMARY KEY, cents INTEGER)');

    $db->begin_work;
    my $ok = eval {
        $db->do('INSERT INTO sales VALUES (101, 1200)');
        sleep 6;
        my $ticket = $mode eq 'fail' ? 101 : 102;
        $db->do('INSERT INTO sales VALUES (?, 1850)', undef, $ticket);
        $db->commit;
        1;
    };
    unless ($ok) {
        my $error = $@;
        $db->rollback;
        die $error unless $mode eq 'fail' && $error =~ /UNIQUE constraint failed/;
        my ($left) = $db->selectrow_array('SELECT COUNT(*) FROM sales');
        die "Rollback left $left rows\n" if $left;
        return { rolled_back => 1 };
    }

    # The same two sales commit in both cases. Only the report filter changes.
    my $minimum = $mode eq 'empty' ? 2000 : 0;
    my $rows = $db->selectall_arrayref(
        'SELECT ticket, cents FROM sales WHERE cents >= ? ORDER BY ticket',
        { Slice => {} }, $minimum);
    return { rows => $rows };
}

1;

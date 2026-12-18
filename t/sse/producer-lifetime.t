use v5.24;
use warnings;
use Test2::V0;
$SIG{ALRM} = sub { die "session test timed out\n" };
alarm 30;
use Future::AsyncAwait;
use Future::Interest;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);

subtest 'the caller observes the pending send and its failure' => sub {
    my $gate = Future->new;
    my $sse = PAGI::SSE->new(scope => sse_scope(), receive => sub { die },
        send => sub { $_[0]{type} eq 'sse.send' ? $gate : Future->done });
    $sse->start->get;
    my $pending = $sse->send('hello');
    ok !$pending->is_ready;
    my $error = bless {}, 'Local::SendError';
    $gate->fail($error);
    is scalar $pending->failure, exact_ref($error);
    ok $sse->is_started, 'a send error does not fabricate a disconnect';
};

subtest 'disconnect detaches the subscriber and the application awaits unsubscribe' => sub {
    my ($next, $cleanup) = (Future->new, Future->new);
    my (@wire, @closed);
    my $sse = PAGI::SSE->new(scope => sse_scope(), receive => sub { die 'unexpected read' },
        send => sub { push @wire, $_[0]{type}; Future->done });
    my $app = (async sub {
        await $sse->start;
        $sse->connection->on_end(sub { push @closed, [@_] });
        my $interest = Future::Interest->new(until => $sse->connection->end_future);
        my $item = await $interest->observe($next);
        await $sse->send($item) if $sse->is_started;
        await $cleanup;
    })->();
    $sse->connection->_mark_disconnected('client_closed');
    ok !$next->is_ready, "upstream work remains owned";
    $next->done("late");
    is \@closed, [['client_closed', undef]];
    is \@wire, ['sse.start'];
    ok !$app->is_ready, 'application still owns the subscription';
    $cleanup->done;
    ok $app->is_done;
};

subtest 'the cookbook publisher waits for every watcher' => sub {
    open my $pod, '<', $INC{'PAGI/SSE.pm'} or die $!;
    my $source = do { local $/; <$pod> };
    my ($section) = $source =~ /^=head2 Broadcast one job's progress to several tabs\n(.*?)^=head2 /ms;
    my $recipe = join "\n", $section =~ /^(    [^\n]*)/mg;
    my ($watch, $publish) = eval $recipe . "\n" . '($watch_job, \&publish_progress)';
    die $@ if $@;

    my $gate = Future->new;
    my (@scopes, @apps, @updates);
    for my $i (0, 1) {
        my $scope = sse_scope();
        push @scopes, $scope;
        push @apps, $watch->($scope, sub { die 'unexpected read' }, sub {
            my ($event) = @_;
            return Future->done unless $event->{type} eq 'sse.send';
            push @updates, [$i, $event->{id}];
            return Future->fail("tab failed\n") if $i && $event->{id} eq '42.1';
            return $i ? Future->done : $gate;
        });
    }
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    my $published = $publish->('42.1', 'running');
    is [sort { $a->[0] <=> $b->[0] } @updates], [[0, '42.1'], [1, '42.1']];
    ok !$published->is_ready, 'one pending send holds the publisher';
    $gate->done;
    ok $published->is_done;
    like $warnings[0], qr/tab failed/, 'reports a failed tab without cancelling the others';

    $scopes[0]{'pagi.connection'}->_mark_disconnected('client_closed');
    ok $apps[0]->is_done;
    ok !$apps[1]->is_ready;
    @updates = ();
    $publish->('42.2', 'done')->get;
    is \@updates, [[1, '42.2']], 'only the remaining tab received the next update';
    $scopes[1]{'pagi.connection'}->_mark_complete;
    ok $apps[1]->is_done;
};

alarm 0;
done_testing;

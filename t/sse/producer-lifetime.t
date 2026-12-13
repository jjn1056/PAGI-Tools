use strict;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);

subtest 'best effort send returns its pending wire result' => sub {
    my ($gate, @wire, @errors);
    my $sse = PAGI::SSE->new(scope => sse_scope(), receive => sub { die 'unexpected read' },
        send => sub { push @wire, $_[0]; return $gate // Future->done });
    $sse->on_error(sub { push @errors, [@_] });
    ok !$sse->try_send('before start')->get;
    $sse->start->get;
    ok $sse->try_send('hello')->get;
    ok $sse->try_send_comment('tick')->get;
    ok $sse->try_send_json(undef)->get;
    ok $sse->try_send_event(data => 'job', id => '2')->get;
    is [@wire[1..4]], [
        {type => 'sse.send', data => 'hello'}, {type => 'sse.comment', comment => 'tick'},
        {type => 'sse.send', data => 'null'}, {type => 'sse.send', data => 'job', id => '2'},
    ];
    my $error = bless {}, 'Local::SendError';
    $gate = Future->fail($error);
    ok !$sse->try_send('failed')->get;
    is \@errors, [[exact_ref($sse), exact_ref($error)]];
    $gate = Future->new;
    my $send = $sse->try_send('pending');
    $sse->connection->_mark_disconnected('client_closed');
    ok !$send->is_ready;
    $gate->done;
    is $send->get, 1;
    ok !$sse->try_send('too late')->get;
    is $wire[-1]{data}, 'pending';
};

subtest 'ordinary and best effort sends remain ordered across waiter cancellation' => sub {
    my (@data, @gates, @completed);
    my $sse = PAGI::SSE->new(scope => sse_scope(), receive => sub { die },
        send => async sub {
            my ($event) = @_;
            return unless $event->{type} eq 'sse.send';
            push @data, $event->{data};
            push @gates, Future->new;
            await $gates[-1];
            push @completed, $event->{data};
        });
    $sse->start->get;
    my $first = $sse->send('first');
    my $second = $sse->try_send('second');
    is \@data, [qw(first second)], 'both sends reached the server in order';
    $first->cancel;
    $second->cancel;
    ok !$gates[0]->is_cancelled;
    ok !$gates[1]->is_cancelled;
    $_->done for @gates;
    is \@completed, [qw(first second)], 'both suspended wire sends finished';
    $sse->connection->_mark_complete;
};

subtest 'disconnect stops the subscription read and the application awaits unsubscribe' => sub {
    my ($next, $cleanup) = (Future->new, Future->new);
    my (@wire, @closed);
    my $sse = PAGI::SSE->new(scope => sse_scope(), receive => sub { die 'unexpected read' },
        send => sub { push @wire, $_[0]{type}; Future->done });
    my $app = (async sub {
        await $sse->start;
        $sse->connection->on_end(sub { push @closed, [@_] });
        await $sse->connection->run_until_end(async sub {
            my $item = await $next;
            await $sse->send($item);
        });
        await $cleanup;
    })->();
    $sse->connection->_mark_disconnected('client_closed');
    ok $next->is_cancelled;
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
            return $i ? Future->done : $gate;
        });
    }
    my $published = $publish->('42.1', 'running');
    is [sort { $a->[0] <=> $b->[0] } @updates], [[0, '42.1'], [1, '42.1']];
    ok !$published->is_ready, 'one pending send holds the publisher';
    $gate->done;
    ok $published->is_done;

    $scopes[0]{'pagi.connection'}->_mark_disconnected('client_closed');
    ok $apps[0]->is_done;
    ok !$apps[1]->is_ready;
    @updates = ();
    $publish->('42.2', 'done')->get;
    is \@updates, [[1, '42.2']], 'only the remaining tab received the next update';
    $scopes[1]{'pagi.connection'}->_mark_complete;
    ok $apps[1]->is_done;
};

done_testing;

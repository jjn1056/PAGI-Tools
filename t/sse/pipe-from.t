use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);
use PAGI::App::Endpoint::SSE;

$SIG{ALRM} = sub { die "pipe test timed out\n" };
alarm 20;

{
    package Local::Subscription;
    sub new { my $class = shift; bless {items => [@_], pulls => 0, releases => 0}, $class }
    sub next_item {
        my ($self) = @_;
        ++$self->{pulls};
        return shift(@{$self->{items}}) // Future->done(undef);
    }
    sub unsubscribe { ++$_[0]{releases}; return $_[0]{cleanup} // Future->done }
    sub stop { die "the pipe must not stop its source\n" }
    sub close { die "the pipe must not close its source\n" }

    package Local::Endpoint;
    use parent -norequire, 'PAGI::App::Endpoint::SSE';
    use Future::AsyncAwait;
    async sub on_connect {
        my ($self, $sse) = @_;
        await $sse->start;
        await $sse->pipe_from($self->{sub});
        await $sse->close if $sse->is_started;
    }
    sub on_disconnect { $_[0]{sub}->unsubscribe }
}

sub stream_with {
    my ($events, $gate) = @_;
    my $sse = PAGI::SSE->new(scope => sse_scope(), receive => sub { die },
        send => sub {
            push @$events, $_[0];
            return $gate if $gate && @$events == 2;
            return Future->done;
        });
    $sse->start->get;
    return $sse;
}

{
    package Local::InvalidFeed;
    sub next_item { return $_[0]{sent}++ ? undef : 'plain' }
}

subtest 'a feed must return a Future' => sub {
    my @events;
    my $sse = stream_with(\@events);
    my $pipe = $sse->pipe_from(bless {}, 'Local::InvalidFeed');
    ok $pipe->is_failed;
    is scalar @events, 1, 'only the start';
};

subtest 'one complete item per event, with no read ahead or automatic close' => sub {
    my ($audit, $read) = (Future->new, Future->new);
    my $record = {id => 7, sequence => 4200, event => 'progress', percent => 50, retry => 10};
    my $sub = Local::Subscription->new((map { Future->done($_) } (0, '', "a\nb")), $read, Future->done(undef), 'never');
    my @events;
    my $sse = stream_with(\@events, $audit);
    my $pipe = $sse->pipe_from($sub);
    is $sub->{pulls}, 1;
    ok !$pipe->is_ready;
    $audit->done;
    is $sub->{pulls}, 4;
    ok !$pipe->is_ready;
    is [map { $_->{data} } @events[1..3]], ['0', '', "a\nb"];
    $read->done($record);
    ok $pipe->is_done && $sse->is_started;
    is $sub->{pulls}, 5, 'stopped at EOF';
    is $sub->{releases}, 0, 'subscription still owned by caller';
    is [sort keys %{$events[4]}], [qw(data type)], 'payload keys do not set SSE metadata';
    is $sse->json_codec->decode($events[4]{data}), $record, 'the whole report is data';
    $sse->send_event(event => 'done', data => 'complete')->get;
    $sse->close->get;
    is [map { $_->{type} } @events], ['sse.start', ('sse.send') x 5, 'sse.close'];
    is $events[5]{event}, 'done';
    $sse->pipe_from($sub)->get;
    is $sub->{pulls}, 5, 'no read on an ended stream';
};

subtest 'two subscribers have independent reads on the same feed' => sub {
    my (@subscribers, @reads, @streams, @pipes, @events);
    my $subscribe = sub {
        my $read = Future->new;
        push @reads, $read;
        push @subscribers, Local::Subscription->new($read);
        return $subscribers[-1];
    };
    for my $i (0, 1) {
        my $sse = $streams[$i] = stream_with($events[$i] = []);
        $pipes[$i] = $sse->pipe_from($subscribe->());
    }
    $streams[0]->connection->_mark_disconnected('client_closed');
    ok !$reads[0]->is_ready && !$pipes[0]->is_ready;
    $reads[0]->fail("late read failure\n");
    is scalar $pipes[0]->failure, "late read failure\n";
    ok !$reads[1]->is_ready && !$pipes[1]->is_ready;
    $_->done('next') for grep { !$_->is_ready } @reads;
    ok $pipes[1]->is_done;
    is $events[0], [{type => 'sse.start', status => 200}];
    is $events[1][1], {type => 'sse.send', data => 'next'};
    is [map { $_->{pulls} } @subscribers], [1, 2];
    is [map { $_->{releases} } @subscribers], [0, 0];
};

for my $mode (qw(audit success read eof)) {
    subtest "endpoint owns the pipe through cleanup on $mode" => sub {
        my $scope = sse_scope();
        my ($audit, $read) = (Future->new, Future->new);
        my $sub = Local::Subscription->new($read, undef);
        $sub->{cleanup} = Future->new;
        my $endpoint = bless {sub => $sub}, 'Local::Endpoint';
        my @events;
        my $app = $endpoint->call($scope, sub { die }, sub {
            my ($event) = @_;
            push @events, $event->{type};
            return $audit if $event->{type} eq 'sse.send';
            $scope->{'pagi.connection'}->_mark_complete if $event->{type} eq 'sse.close';
            return Future->done;
        });
        my $error = bless {}, 'Local::Failure';
        if ($mode eq 'read') {
            $read->fail($error);
            is \@events, ['sse.start'];
        } elsif ($mode eq 'eof') {
            $read->done(undef);
            is \@events, [qw(sse.start sse.close)];
        } else {
            $read->done('first');
            $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
            ok !$audit->is_ready && !$app->is_ready;
            is $sub->{releases}, 0;
            $mode eq 'audit' ? $audit->fail($error) : $audit->done;
            is \@events, [qw(sse.start sse.send)];
        }
        is $sub->{pulls}, 1;
        is $sub->{releases}, 1;
        ok !$app->is_ready, 'awaiting unsubscribe';
        $sub->{cleanup}->done;
        if ($mode eq 'read' || $mode eq 'audit') { is scalar $app->failure, exact_ref($error) }
        else { ok $app->is_done }
        is $sub->{releases}, 1;
    };
}
alarm 0;
done_testing;

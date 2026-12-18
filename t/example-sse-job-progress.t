use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Test::Client;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
my $app = do './examples/sse/job-progress.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my @steps = qw(queued running complete);
for my $case ([undef, [1,2,3]], ['2',[3]], ['unknown',[1,2,3]]) {
    my ($last, $ids) = @$case;
    my $peer = $client->sse('/jobs', headers => defined $last ? [['last-event-id', $last]] : []);
    for my $id (@$ids) {
        my $event = $peer->receive_event;
        is [$event->{event}, $event->{id}, $event->{data}], ['progress', "$id", $steps[$id-1]];
    }
    is $peer->receive_event, undef;
}
is $client->sse('/jobs', headers => [['last-event-id', '3']])->status, 204;

subtest 'a disconnect during a progress update leaves that send with the application' => sub {
    my $scope = sse_scope();
    my $audit = Future->new;
    my $late = Future->new;
    my @events;
    my $work = $app->($scope, sub { die 'no read expected' }, sub {
        my ($event) = @_;
        push @events, $event->{type};
        return $late unless $scope->{'pagi.connection'}->is_connected;
        return $event->{type} eq 'sse.send' ? $audit : Future->done;
    });
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    ok !$work->is_ready;
    $audit->done;
    ok !$work->is_ready, 'the second update waits for its own send';
    my @error = ("client left\n", 'pagi.disconnected', 'client_closed', 7);
    $late->fail(@error);
    is [$work->failure], \@error;
    is \@events, [qw(sse.start sse.send sse.send)], 'no third update or close';
};

my $post = do './examples/sse/post-topic.pl' or die $@ || $!;
for my $case (
    [[{type => 'sse.request', body => 'bu', more => 1},
      {type => 'sse.request', body => '', more => 1},
      {type => 'sse.request', body => 'ilds', more => 0}], [qw(sse.start sse.send sse.close)]],
    [[{type => 'sse.request', body => 'builds', more => 1}, {type => 'sse.disconnect'}], []],
) {
    my ($events, $expected) = @$case;
    my $scope = sse_scope(method => 'POST');
    my $c = $scope->{'pagi.connection'};
    my @sent;
    my $call = $post->($scope, sub {
        my $event = shift @$events or die 'extra read';
        $c->_mark_complete if $event->{type} eq 'sse.disconnect';
        Future->done($event);
    }, sub {
        my ($event) = @_;
        push @sent, $event;
        $c->_mark_response_started if $event->{type} eq 'sse.start';
        $c->_mark_complete if $event->{type} eq 'sse.close';
        Future->done;
    });
    if (@$expected) {
        ok $call->is_done, 'final bytes complete the topic';
    } else {
        ok $call->is_failed, 'a clean early response leaves an incomplete request';
        my (undef, $category) = $call->failure;
        is $category, undef, 'a clean end has no disconnect category';
    }
    is [map { $_->{type} } @sent], $expected;
    is $sent[1]{data}, 'builds' if @sent;
}

subtest 'a valid topic prefix does not authorize a subscription before EOF' => sub {
    my $scope = sse_scope(method => 'POST');
    my $last = Future->new;
    my @input = (Future->done({type => 'sse.request', body => 'builds', more => 1}), $last);
    my $call = $post->($scope, sub { shift @input }, sub { die 'unexpected send' });
    ok !$call->is_ready;
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    my @error = ("upload interrupted\n", 'pagi.disconnected', 'client_closed', 19);
    $last->fail(@error);
    is [$call->failure], \@error;
};
done_testing;

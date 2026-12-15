use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Test::Client;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
$SIG{ALRM} = sub { die "example test timed out\n" };
alarm 30;

use JSON::MaybeXS qw(decode_json);
my $app = do './examples/sse/feed.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my @log;
local $SIG{__WARN__} = sub { push @log, @_ };
for my $path (qw(/piped /manual /json)) {
    my $peer = $client->sse($path);
    my $event = $peer->receive_event;
    my $manual = $path eq '/manual';
    is $event->{id}, $manual ? '4200' : undef;
    is $event->{event}, $manual ? 'progress' : undef;
    is decode_json($event->{data}), { id => 7, sequence => 4200, event => 'progress', percent => 50 };
    my @items = map { $peer->receive_event->{data} } 1 .. 4;
    is \@items, $path eq '/json' ? ['"ready"', '0', '""', '"a\nb"'] : ['ready', '0', '', "a\nb"];
    my $last = $peer->receive_event;
    is [$last->{event}, $last->{data}], ['done', 'complete'];
    is $peer->receive_event, undef;
    is [splice @log], ["report unsubscribed\n"];
}
is $client->sse('/unknown')->status, 404;

subtest 'client leaves during a middleware send' => sub {
    my $audit = Future->new;
    my ($call, @events);
    my $held = PAGI::Test::Client->new(app => sub {
        my ($scope, $receive, $send) = @_;
        return $call = $app->($scope, $receive, async sub {
            my ($event) = @_;
            push @events, $event->{type};
            await $send->($event);
            await $audit if $event->{type} eq 'sse.send';
        });
    });
    my $peer = $held->sse('/piped');
    $peer->close;
    ok !$audit->is_ready && !$call->is_ready;
    is \@log, [];
    $audit->fail("audit lost\n");
    is scalar $call->failure, "audit lost\n";
    is \@events, [qw(sse.start sse.send)];
    is \@log, ["report unsubscribed\n"];
};

alarm 0;
done_testing;

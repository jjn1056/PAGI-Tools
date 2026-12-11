use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;
use PAGI::State;

{
    package Local::Source;
    sub scope { return $_[0]{scope} }
}

my $bytes = "\x85\xA0\xC3\xA0\xC9";
my $queue = [];
my $values = { queue => $queue, enabled => 0, optional => undef, bytes => $bytes };
my $scope = { type => 'http', state => $values };
my $source = bless { scope => $scope }, 'Local::Source';
my $conn = PAGI::HTTPConnection->new(scope => $scope);
for my $state (PAGI::State->new(scope => $scope), PAGI::State->new(source => $source), $conn->state) {
    is $state->get('bytes'), $bytes, 'required bytes';
    is $state->get('enabled', 1), 0, 'present false value wins';
    is $state->get('optional', 1), undef, 'present undef wins';
    is $state->get('missing', 0), 0, 'false default';
    is $state->get('missing', undef), undef, 'explicit undef default';
    like dies { $state->get('enabld') }, qr/enabld.*Available keys: bytes, enabled, optional, queue/, 'typo diagnostic';
    ok $state->exists('optional') && !$state->exists('missing'), 'method presence check';
    is [$state->get_many(qw(bytes enabled bytes))], [$bytes, 0, $bytes], 'required values in order';
    like dies { my @values = $state->get_many(qw(enabled enabld)) }, qr/enabld/, 'group lookup requires every key';
    is $state->{missing}, undef, 'ordinary missing-key read';
    ok exists $state->{optional} && !exists $state->{missing}, 'hash presence check';
    is [sort keys %$state], [sort keys %$values], 'enumerate application keys';
    is [@{$state}{qw(optional enabled)}], [undef, 0], 'ordinary hash slice';
    is $state->{queue}, exact_ref($queue), 'resources retain identity';
    for my $write (sub { $state->{new} = 1 }, sub { ++$state->{enabled} },
                   sub { delete $state->{queue} }, sub { %$state = () }) {
        like dies { $write->() }, qr/Application state is read-only/, 'top-level mutation refused';
    }
}
is $scope->{state}, { queue => [], enabled => 0, optional => undef, bytes => $bytes }, 'failed writes leave backing state intact';
my $reader = $conn->state;
push @{ $reader->{queue} }, 'job';
is $queue, ['job'], 'can use a shared mutable resource';
$values->{ready} = 1;
is $reader->{ready}, 1, 'view follows backing hash';

my $bare = { type => 'http' };
my $absent = PAGI::State->new(scope => $bare);
is [keys %$absent], [], 'no lifespan state is an empty view';
like dies { $absent->get('db') }, qr/no application state.*lifespan/, 'absent state diagnosis';
is $absent->get('db', 'offline'), 'offline', 'optional access without lifespan';
ok !exists $bare->{state}, 'reader leaves absent state alone';
my $empty = PAGI::State->new(scope => { state => {} });
like dies { $empty->get('db') }, qr/Available keys: \(none\)/, 'supplied empty state is distinguishable';

for my $args ([], [scope => {}, source => $source], [scope => []], [source => {}], [scope => { state => [] }]) {
    ok dies { PAGI::State->new(@$args) }, 'bad constructor input rejected';
}

subtest 'lifespan example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/connection-state.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app, lifespan => 1);
    $client->start;
    for my $count (1, 2) {
        is $client->get('/')->json, { service => 'reports', requests => $count }, 'worker metrics shared across requests';
    }
    $client->stop;
};
done_testing;

use v5.24;
use warnings;
use Test2::V0;
use PAGI::Request;
use PAGI::SSE;
use PAGI::WebSocket;
use PAGI::Stash qw(stash);

my $data = { order_id => 42 };
my $scope = { type => 'http', 'pagi.stash' => $data, state => { order_id => 1 } };
my $req = PAGI::Request->new(scope => { %$scope }, receive => sub { die 'unexpected read' });
my $log = PAGI::Stash->new($scope);
my $order = stash($req);

is $order->get('order_id'), 42, 'reads a value supplied by the framework';
$order->set(order_id => 43, paid => 0, shipped => undef);
is [$log->get_many(qw(paid order_id shipped))], [0, 43, undef], 'copy and original share values';
is $data->{order_id}, 43, 'the underlying hash is still the original';
is $req->state->get('order_id'), 1, 'application state is separate';
ok $log->exists('shipped'), 'a stored undef is present';
is $log->get('shipped', 1), undef;
is $log->get('paid', 1), 0;
is $log->get('discount', 0), 0;
is $log->get('discount', undef), undef;
ok !$log->exists('discount'), 'a default does not populate the stash';
like dies { $log->get('paod') }, qr/paod.*Available keys: order_id, paid, shipped/, 'typo points to known keys';
like dies { $log->get_many(qw(paid missing)) }, qr/missing/, 'every requested key is required';
$order->delete('paid');
ok !$log->exists('paid'), 'a removed key is gone for every reader';

for my $class (qw(PAGI::SSE PAGI::WebSocket)) {
    my $type = $class eq 'PAGI::SSE' ? 'sse' : 'websocket';
    my $stream = $class->new(scope => { type => $type, 'pagi.stash' => {} });
    stash($stream)->set(topic => 'news');
    is stash($stream->scope)->get('topic'), 'news', "works with $type";
}

my $bare = { type => 'http' };
like dies { stash($bare) }, qr/PAGI::Middleware::Stash/, 'missing stash points to the fix';
ok !exists $bare->{'pagi.stash'}, 'a lookup never installs a private stash';
done_testing;

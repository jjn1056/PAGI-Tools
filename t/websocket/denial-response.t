use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Response::Text;
use PAGI::Test::Client;
use PAGI::WebSocket;

my $client = PAGI::Test::Client->new(app => async sub {
    my ($scope, $receive, $send) = @_;
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    if ($scope->{path} eq '/default') {
        await $ws->close_or_deny;
    } else {
        my $called;
        like dies { $ws->deny(sub { ++$called })->get }, qr/application object/;
        ok !$called;
        await $ws->deny(PAGI::Response::Text->new(status => 401, content => 'sign in',
            headers => [['x-login', 'needed']]));
    }
    return;
});
my $peer = $client->websocket('/private');
ok $peer->refused;
my $res = $peer->response;
is $res->status, 401;
is $res->content, 'sign in';
is $res->header('x-login'), 'needed';
is $client->websocket('/default')->response->status, 403;
{
    package Local::PendingDenial;
    sub to_app { my ($self) = @_; return sub { $self->{pending} } }
}
use lib 't/lib';
use PAGITest::Connected qw(ws_scope);
my $scope = ws_scope();
my $ws = PAGI::WebSocket->new(scope => $scope, receive => sub {die}, send => sub {die});
ok !$ws->_was_accepted, 'unanswered handshake created no session';
my $work = Future->new;
my $denial = $ws->deny(bless {pending => $work}, 'Local::PendingDenial');
$denial->cancel;
ok $work->is_cancelled, 'the refusal app owns cancellation of its work';
my $retry = Future->new;
my $answer = $ws->deny(bless {pending => $retry}, 'Local::PendingDenial');
ok !$answer->is_ready, 'cancellation left the request unanswered';
$retry->fail("refusal failed\n");
is scalar $answer->failure, "refusal failed\n";
$ws->connection->_mark_disconnected('client_closed');
done_testing;

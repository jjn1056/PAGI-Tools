use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Request;
use PAGI::Test::ConnectionState;

subtest 'reading terminal facts leaves the body alone' => sub {
    for my $clean (0, 1) {
        my $connection = PAGI::Test::ConnectionState->new;
        my $reads = 0;
        my $req = PAGI::Request->new(
            scope => { type => 'http', 'pagi.connection' => $connection },
            receive => sub { ++$reads; die 'unexpected read' },
        );
        ok !$req->is_closed;
        is [$req->disconnect_reason, $req->disconnect_detail], [undef, undef];
        if ($clean) { $connection->_mark_complete }
        else { $connection->_mark_disconnected('client_closed', 'tab closed') }
        ok $req->is_closed;
        is [$req->disconnect_reason, $req->disconnect_detail],
            $clean ? [undef, undef] : ['client_closed', 'tab closed'];
        is $reads, 0;
    }
};

my $bytes = "\x00\x85\xA0\xC3\xA0\xC9";
{
    my $type = 'http';
    my $scope = { type => $type, method => 'POST', path => '/echo' };
    my $last = Future->new;
    my @events = (Future->done({ type => "$type.request", body => $bytes, more => 1 }), $last);
    my $calls = 0;
    my $receive = sub { ++$calls; return shift @events };
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    is $req->receive, exact_ref($receive), 'receive exposes the original callback';
    is $req->method, 'POST', "$type method";
    is $req->path, '/echo', 'inherited path';
    is $calls, 0, 'metadata reads leave input available';
    my $a = $req->body;
    my $b = $req->body;
    ok !$a->is_ready, 'body waits for final event';
    is $calls, 2, 'overlapping reads share the receive loop';
    $last->done({ type => "$type.request", body => '0' });
    is $_->get, $bytes . '0', "$type buffered bytes" for $a, $b, $req->body;
    is $calls, 2, 'cached result';

    my $state = PAGI::Test::ConnectionState->new;
    $state->_mark_disconnected('client_closed');
    my @partial = (
        { type => "$type.request", body => '0', more => 1 },
        { type => "$type.disconnect" },
    );
    my $partial = PAGI::Request->new(scope => { %$scope, 'pagi.connection' => $state },
        receive => sub { die 'read after disconnect' unless @partial; Future->done(shift @partial) });
    for (1 .. 2) {
        my $error = dies { $partial->body->get };
        isa_ok $error, ['PAGI::Exception::ClientDisconnect'];
        is $error->reason, 'client_closed', 'buffered read retains the disconnect reason' if ref $error;
    }
    for my $end ({ type => "$type.disconnect" }, undef) {
        my $lost = PAGI::Request->new(scope => $scope, receive => sub { Future->done($end) });
        isa_ok dies { $lost->body->get }, ['PAGI::Exception::ClientDisconnect'], 'disconnect before the first byte';
    }
    my @end = ({ type => "$type.request" }, { type => "$type.disconnect" });
    my $empty = PAGI::Request->new(scope => $scope, receive => sub { Future->done(shift @end) });
    is $empty->body->get, '', 'final empty request event completes the body';
    is scalar @end, 1, 'later disconnect belongs to the connection';
}

my $http = { type => 'http' };
like dies { PAGI::Request->new(scope => $http) }, qr/receive coderef/, 'receive is required';
like dies { PAGI::Request->new(scope => $http, receive => undef) }, qr/receive coderef/, 'undefined receive';
like dies { PAGI::Request->new(scope => $http, receive => {}) }, qr/receive coderef/, 'invalid receive argument';
for my $scope ({}, map { {type => $_} } qw(websocket sse lifespan unknown)) {
    like dies { PAGI::Request->new(scope => $scope) }, qr/requires an HTTP scope/, 'reject non-HTTP scope at construction';
}

my $malformed = PAGI::Request->new(scope => $http, receive => sub { Future->done('not an event') });
ok dies { $malformed->body->get }, 'a malformed receive result fails the read';
my $wrong_kind = PAGI::Request->new(scope => $http, receive => sub { Future->done({type => 'sse.request'}) });
like dies { $wrong_kind->body->get }, qr/unexpected request-body event/, 'wrong event type on HTTP scope';

my $pending = Future->new;
my $waiting = PAGI::Request->new(scope => { type => 'http' }, receive => sub { $pending });
my $reading = $waiting->body;
$reading->cancel;
ok $pending->is_cancelled, 'cancelling the read cancels the outstanding receive';
ok $waiting->body->is_cancelled, 'a cancelled read stays cancelled';

my $calls = 0;
my $broken = PAGI::Request->new(scope => { type => 'http' }, receive => sub {
    ++$calls;
    return Future->fail('receive failed');
});
like dies { $broken->body->get }, qr/receive failed/, 'receive failure propagates' for 1 .. 2;
is $calls, 1, 'failed input is not consumed again';

subtest 'binary echo example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/request/body.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->post('/', body => $bytes)->content, $bytes, 'POST echoes bytes unchanged';
    is $client->post('/', body => 'x' x (1024 * 1024 + 1))->status, 413, 'echo endpoint caps incoming bytes';
    is $client->get('/')->status, 405, 'GET rejected';
};
done_testing;

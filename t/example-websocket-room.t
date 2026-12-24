use v5.24;
use warnings;
use utf8;
use Test2::V0;
use Future::IO;
use PAGI::Test::Client;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope send_to);
plan skip_all => 'example requires Perl 5.40' if $] < 5.040;

use lib 'examples/websocket/echo-room/lib';
local $ENV{PAGI_HOME};
my $app = do './examples/websocket/echo-room/lib/EchoRoom/App.pm' or die $@ || $!;
isa_ok $app, 'PAGI::App::Runnable';
my $browser = PAGI::Test::Client->new(app => $app);
my @log;
local $SIG{__WARN__} = sub { push @log, @_ };

ok $browser->websocket('/echo')->refused, 'visit the page to join';
my $page = $browser->get('/');
is $page->status, 200;
is $page->headers->get_single('Cache-Control'), 'no-store';
my $session = $browser->get('/session');
is $session->headers->get_single('Cache-Control'), 'no-store';
is $session->headers->get_all('Set-Cookie'), [], 'the page cookie stays on the page response';
my $token = $browser->cookie('pagi_echo_room');
like $token, qr/\A[0-9a-f]{48}\z/;
ok $browser->websocket('/echo', headers => [['origin', 'http://other.test']])->refused, 'browser origin must match';
my $one = $browser->websocket('/echo');
my $first = $one->receive_json;
is $first->{kind}, 'first visit';
$one->send_text("a\x{301}b");
is $one->receive_json->{entry}{echo}, "ba\x{301}", 'reverse whole graphemes';

my $separate = PAGI::Test::Client->new(app => EchoRoom::App->new);
$separate->set_cookie(pagi_echo_room => $token);
is $separate->get('/session')->status, 410, 'a token belongs to its app instance';
$separate->get('/');
my $independent = $separate->websocket('/echo');
is $independent->receive_json->{room}, $first->{room}, 'each app starts its own room count';
$independent->close;

my $two = $browser->websocket('/echo');
is $two->receive_json->{kind}, 'additional connection';
$one->close(1000, 'Done for today');
$two->simulate_abnormal_close(reason => 'read_error');
ok grep(/socket=1 disconnected code=1000 .*remaining=1 reason="Done for today"$/, @log), 'other tab is still connected';
ok grep(/socket=2 disconnected .*cause=read_error remaining=0$/, @log), 'abnormal end logged';

my $back = $browser->websocket('/echo');
my $welcome = $back->receive_json;
is $welcome->{room}, $first->{room};
is $welcome->{kind}, 'resumed';
is scalar @{$welcome->{history}}, 1;
# Dispatch can fail before the peer answers our close. Its visit is already over.
my $broken = $browser->websocket('/echo', close_mode => 'manual');
$broken->receive_json;
{
    no warnings qw(redefine once);
    local *EchoRoom::echo = sub { die "room formatter failed\n" };
    $broken->send_text('broken');
}
is $app->{rooms}{$token}->remaining_visits, 1, 'handler removed just the failing visit';
like dies { $broken->complete_close }, qr/room formatter failed/;
$back->send_text('ok');
is $back->receive_json->{entry}{echo}, 'ko', 'other visit survives the error';

my $other = PAGI::Test::Client->new(app => $app);
$other->get('/');
my $peer = $other->websocket('/echo');
is $peer->receive_json->{history}, [], 'a different browser has its own history';
# A third tab is waiting on accept when the browser clears the session.
my $pending_scope = ws_scope(path => '/echo', headers => [['cookie', "pagi_echo_room=$token"]]);
my $accept = Future->new;
my @wire;
my $send = send_to($pending_scope, \@wire);
my $pending = $app->websocket($pending_scope, sub { die 'unexpected receive' }, sub {
    $send->(@_);
    return $_[0]{type} eq 'websocket.accept' ? $accept : Future->done;
});
ok !$pending->is_ready;
is $browser->delete('/session')->status, 204;
is $back->close_code, 4001;
$accept->done;
ok $pending->is_done;
is [map { $_->{type} } @wire], ['websocket.accept', 'websocket.close'];
is $wire[-1]{code}, 4001, 'revoked during admission; no welcome or registered visit';
is $browser->get('/session')->status, 410;
$browser->set_cookie(pagi_echo_room => $token);
ok $browser->websocket('/echo')->refused, 'old token is revoked server-side';
$browser->get('/');
isnt $browser->cookie('pagi_echo_room'), $token;
my $new_token = $browser->cookie('pagi_echo_room');
my $welcome_scope = ws_scope(path => '/echo', headers => [['cookie', "pagi_echo_room=$new_token"]]);
my @events;
my $normal_send = send_to($welcome_scope, \@events);
my $failed = $app->websocket($welcome_scope, sub { die 'unexpected receive' }, sub {
    return Future->fail("welcome send failed\n") if $_[0]{type} eq 'websocket.send';
    return $normal_send->(@_);
});
is $failed->failure, "welcome send failed\n";
is $app->{rooms}{$new_token}->remaining_visits, 0, 'released even when the welcome send failed';
$welcome_scope->{'pagi.connection'}->_mark_disconnected('write_error');
subtest 'a visit survives only until the interrupted welcome settles' => sub {
    my $scope = ws_scope(path => '/echo', headers => [['cookie', "pagi_echo_room=$new_token"]]);
    my $welcome = Future->new;
    my @wire;
    my $send = send_to($scope, \@wire);
    my $call = $app->websocket($scope, sub { die 'unexpected receive' }, sub {
        return $welcome if $_[0]{type} eq 'websocket.send';
        return $send->(@_);
    });
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    ok !$call->is_ready;
    is $app->{rooms}{$new_token}->remaining_visits, 1;
    my @error = ("interrupted\n", 'pagi.disconnected', 'client_closed');
    $welcome->fail(@error);
    is [$call->failure], \@error;
    is $app->{rooms}{$new_token}->remaining_visits, 0;
    is [map { $_->{type} } @wire], [qw(websocket.accept websocket.keepalive)];
};

$peer->send_text('x' x 501);
is $peer->close_code, 1009;
is $peer->close_reason, 'Message too long';
unlike join('', @log), qr/\Q$token\E/, 'session secret is never logged';

subtest 'a cookie cannot revive an expired room between sweeps' => sub {
    my $worker = EchoRoom::App->new;
    my $client = PAGI::Test::Client->new(app => $worker);
    $client->get('/');
    my $old = $client->cookie('pagi_echo_room');
    $worker->{rooms}{$old}{last_seen} = time - 3601;
    is $client->get('/session')->status, 410;
    ok $client->websocket('/echo')->refused;
    $client->get('/');
    isnt $client->cookie('pagi_echo_room'), $old;
};

subtest 'one timer per worker expires idle rooms without page visits' => sub {
    my @timers;
    no warnings 'redefine';
    local *Future::IO::sleep = sub { push @timers, Future->new; return $timers[-1] };
    my $worker = EchoRoom::App->new;
    my $client = PAGI::Test::Client->new(app => $worker, lifespan => 1);
    $client->start;
    $client->get('/');
    my $active = $client->cookie('pagi_echo_room');
    my $ws = $client->websocket('/echo');
    $ws->receive_json;
    my $idle = PAGI::Test::Client->new(app => $worker);
    $idle->get('/');
    my $old = $idle->cookie('pagi_echo_room');
    $worker->{rooms}{$_}{last_seen} = time - 3601 for ($active, $old);
    my $fresh = PAGI::Test::Client->new(app => $worker);
    $fresh->get('/');
    ok exists $worker->{rooms}{$old}, 'a page visit leaves other rooms alone';
    is scalar @timers, 1;
    $timers[0]->done;
    ok !exists $worker->{rooms}{$old}, 'the worker reclaims the idle room';
    is $fresh->get('/session')->status, 204;
    is $client->get('/session')->status, 204, 'an open socket protects the room';
    $ws->close;
    $timers[1]->done;
    is $client->get('/session')->status, 204, 'disconnect restarts the idle period';
    $client->stop;
    ok $timers[2]->is_cancelled, 'shutdown wakes the idle loop';
    is scalar @timers, 3, 'shutdown scheduled no more work';
};

subtest 'a room can expire while the upgrade is in flight' => sub {
    my $worker = EchoRoom::App->new;
    my $client = PAGI::Test::Client->new(app => $worker);
    $client->get('/');
    my $id = $client->cookie('pagi_echo_room');
    my $scope = ws_scope(path => '/echo', headers => [['cookie', "pagi_echo_room=$id"]]);
    my @events;
    my $send = send_to($scope, \@events);
    my $gate = Future->new;
    my $run = $worker->websocket($scope, sub { die 'unexpected receive' }, sub {
        $send->(@_);
        return $_[0]{type} eq 'websocket.accept' ? $gate : Future->done;
    });
    $worker->{rooms}{$id}{last_seen} = time - 3601;
    $gate->done;
    ok $run->is_done;
    is [map { $_->{type} } @events], [qw(websocket.accept websocket.close)];
    is $events[-1]{code}, 4001;
};

subtest 'worker observes expiry failure immediately and at shutdown' => sub {
    my $timer = Future->new;
    no warnings 'redefine';
    local *Future::IO::sleep = sub { $timer };
    my $client = PAGI::Test::Client->new(app => EchoRoom::App->new, lifespan => 1);
    $client->start;
    like warnings { $timer->fail("clock failed\n") }, [match qr/Room expiry stopped: clock failed/];
    like dies { $client->stop }, qr/cleanup failed: clock failed/;
};
done_testing;

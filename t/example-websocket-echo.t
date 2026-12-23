use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Test::Client;
plan skip_all => 'example requires Perl 5.40' if $] < 5.040;

my $app = do './examples/websocket/echo.pl' or die $@ || $!;
my @wire;
my $client = PAGI::Test::Client->new(app => sub {
    my ($scope, $receive, $send) = @_;
    return $app->($scope, $receive, sub { push @wire, $_[0]{type}; return $send->(@_) });
});
$client->websocket('/', sub {
    my ($peer) = @_;
    $peer->send_text('');
    is $peer->receive_text, '';
    $peer->send_bytes("\x00\xff");
    is $peer->receive_bytes, "\x00\xff";
    $peer->send_text('0');
    is $peer->receive_text, '0';
    $peer->send_bytes('');
    is $peer->receive_bytes, '';
    $peer->send_bytes('bye');
    is $peer->receive_bytes, 'bye', 'only a text command closes the session';
    $peer->send_text('bye');
    is $peer->close_code, 1000;
});
is scalar(grep { $_ eq 'websocket.close' } @wire), 1, 'one application close';
@wire = ();
my $gone = $client->websocket('/');
ok lives { $gone->simulate_abnormal_close(reason => 'read_error') };
is \@wire, ['websocket.accept'], 'no application close after abnormal end';
use lib 't/lib';
use PAGITest::Connected qw(ws_scope);
my $scope = ws_scope();
my $gate = Future->new;
@wire = ();
my $handshake = $app->($scope, sub {die 'unexpected read'}, sub { push @wire, $_[0]{type}; return $gate });
$scope->{'pagi.connection'}->_mark_response_started;
$scope->{'pagi.connection'}->_mark_disconnected('client_closed');
$gate->done;
ok PAGI::Test::_Drive::drive($handshake, 1);
ok $handshake->is_done;
is \@wire, ['websocket.accept'], 'client left while middleware held accept';

for my $fail (0, 1) {
    subtest 'peer acknowledges bye before middleware ' . ($fail ? 'fails' : 'finishes') => sub {
        my $audit = Future->new;
        my ($call, $closes);
        my $browser = PAGI::Test::Client->new(app => sub {
            my ($scope, $receive, $send) = @_;
            return $call = $app->($scope, $receive, async sub {
                my ($event) = @_;
                await $send->($event);
                if ($event->{type} eq 'websocket.close') {
                    ++$closes;
                    await $audit;
                }
            });
        });
        my $peer = $browser->websocket('/');
        $peer->send_text('bye');
        is $peer->close_code, 1000;
        ok !$call->is_ready, 'application still owns the close send';
        if ($fail) {
            $audit->fail("audit failed\n");
            is scalar $call->failure, "audit failed\n";
        } else {
            $audit->done;
            ok $call->is_done;
        }
        is $closes, 1;
    };
}

subtest 'an interrupted echo stops the reader without a second close' => sub {
    my $scope = ws_scope();
    my $write = Future->new;
    my ($reads, @sent);
    my $work = $app->($scope, sub {
        ++$reads;
        return Future->done({type => 'websocket.receive', text => 'hello'});
    }, sub {
        push @sent, $_[0]{type};
        return $_[0]{type} eq 'websocket.send' ? $write : Future->done;
    });
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    ok !$work->is_ready;
    my @error = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'echo');
    $write->fail(@error);
    is [$work->failure], \@error;
    is $reads, 1;
    is \@sent, [qw(websocket.accept websocket.send)];
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::IO;
use JSON::PP qw(decode_json);

plan skip_all => 'example needs the IO::Async backend for waitpid'
    unless eval { require Future::IO::Impl::IOAsync; 1 };

use PAGI::Test::Client;
use PAGI::Test::ConnectionState;

local $ENV{PAGI_HOME};
my $app = do './examples/report-room/app.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
like $client->get('/')->text, qr/<title>Report room/, 'serves the page beside the app';

subtest 'the ledger runs in a fresh child and returns after collection' => sub {
    plan skip_all => 'install the report room worker dependencies'
        unless eval { require Future::IO::Function; Future::IO::Function->VERSION('0.002000'); 1 };

    # Exercise the worker without SQLite or the six-second pause.
    no warnings qw(redefine once);
    local *Batch::ledger = sub { return { pid => $$, mode => $_[0] } };
    my $reply = Batch::run_ledger('sales')->get;
    ok $reply->{pid} && $reply->{pid} != $$, 'ledger ran outside the server' or return;
    is $reply->{mode}, 'sales', 'worker received the selected report';
    is waitpid($reply->{pid}, 0), -1, 'child was already reaped';
};

my ($ledger, $timer);
no warnings qw(redefine once);
local *Batch::run_ledger = sub { $ledger = Future->new };
local *Future::IO::sleep = sub { $timer = Future->new };

sub request {
    my ($method, $path, $expected) = @_;
    my @sent;
    $app->({type => 'http', method => $method, path => $path,
            'pagi.connection' => PAGI::Test::ConnectionState->new},
        sub { die 'unexpected receive' }, sub { push @sent, $_[0]; Future->done })->get;
    is $sent[0]{status}, $expected, "$method $path";
    return decode_json($sent[-1]{body});
}

sub viewer {
    my ($path, $gate) = @_;
    my $conn = PAGI::Test::ConnectionState->new;
    my @sent;
    my $call = $app->({type => 'sse', method => 'GET', path => $path,
                       'pagi.connection' => $conn},
        sub { die 'unexpected receive' }, sub {
            my ($event) = @_;
            push @sent, $event;
            return $gate if $gate && ($event->{event} // '') eq 'result';
            return Future->done;
        });
    return ($call, $conn, \@sent);
}

subtest 'one disconnect, one deadline and one successful empty result' => sub {
    my $id = request('POST', '/run/empty', 202)->{id};
    is request('POST', '/run/fail', 409)->{id}, $id, 'busy worker keeps the job';
    my ($a, $left, $silent) = viewer("/watch/$id/short");
    my $unused_timer = $timer;
    my ($b, $impatient, $early) = viewer("/watch/$id/short");
    my ($c, $patient, $full) = viewer("/watch/$id");
    is request('GET', '/state', 200)->{waiting}, 3;
    $left->_mark_disconnected('client_closed');
    ok $a->is_done && $unused_timer->is_cancelled, 'only A stopped';
    is [map { $_->{type} } @$silent], [qw(sse.start sse.send)], 'no late send or close';
    $timer->done;
    ok $b->is_done && !$c->is_ready && !$ledger->is_ready;
    is $early->[-2]{event}, 'withdrawn';
    is request('GET', '/state', 200)->{waiting}, 1;
    like warnings { $ledger->done({rows => []}) }, [qr/committed, 0 matches/];
    ok $c->is_done;
    is $full->[-2]{event}, 'result';
    is decode_json($full->[-2]{data}), [];
    is $full->[-1]{type}, 'sse.close';
    is request('GET', '/state', 200)->{waiting}, 0;
    my ($late, undef, $again) = viewer("/watch/$id/short");
    ok $late->is_done;
    is $again->[-2]{event}, 'result', 'rejoin after commit';
};

subtest 'cancelling a viewer retires its deadline and observer' => sub {
    my $id = request('POST', '/run/sales', 202)->{id};
    my ($call, $conn) = viewer("/watch/$id/short");
    $call->cancel;
    ok $timer->is_cancelled, 'the timer belonged to that viewer';
    is scalar keys %{$conn->{end_future}}, 0, 'observer released';
    is request('GET', '/state', 200)->{waiting}, 0;
    ok !$ledger->is_ready, 'the worker still owns the batch';
    like warnings { $ledger->done({rows => []}) }, [qr/committed/];
};

subtest 'clock failure keeps its category and detail' => sub {
    my $id = request('POST', '/run/sales', 202)->{id};
    my ($call, $conn) = viewer("/watch/$id/short");
    my @failure = ("clock failed\n", 'clock', 10);
    $timer->fail(@failure);
    is [$call->failure], \@failure;
    is scalar keys %{$conn->{end_future}}, 0;
    is request('GET', '/state', 200)->{waiting}, 0;
    ok !$ledger->is_ready;
    like warnings { $ledger->done({rows => []}) }, [qr/committed/];
};

subtest 'a middleware send can fail after disconnect' => sub {
    my $id = request('POST', '/run/sales', 202)->{id};
    my $gate = Future->new;
    my ($call, $conn, $sent) = viewer("/watch/$id/short", $gate);
    like warnings { $ledger->done({rows => [{ticket => 101}]}) }, [qr/committed/];
    ok $timer->is_cancelled, 'work beat the private deadline';
    $conn->_mark_disconnected('client_closed');
    ok !$gate->is_ready && !$call->is_ready, 'still owns send';
    $gate->fail("late audit failure\n");
    like scalar $call->failure, qr/late audit failure/;
    is $sent->[-1]{event}, 'result', 'no synthetic close';
};

subtest 'the worker observes rollback after everyone leaves' => sub {
    my $id = request('POST', '/run/fail', 202)->{id};
    my ($call, $conn) = viewer("/watch/$id");
    $conn->_mark_disconnected('client_closed');
    ok $call->is_done && !$ledger->is_ready;
    like warnings { $ledger->done({rolled_back => 1}) }, [qr/rolled back/];
    is request('GET', '/state', 200)->{status}, 'rolled_back';
    my ($late, undef, $sent) = viewer("/watch/$id");
    ok $late->is_done;
    is [@{$sent->[-2]}{qw(event data)}], ['failed', 'rolled_back'];
};

subtest 'losing the POST reply leaves the accepted job running' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $body = Future->new;
    my $call = $app->({type => 'http', method => 'POST', path => '/run/sales',
                       'pagi.connection' => $conn},
        sub { die 'unexpected receive' }, sub {
            my ($event) = @_;
            return Future->done if $event->{type} eq 'http.response.start';
            return $body;
        });
    $conn->_mark_disconnected('client_closed');
    my @error = ("lost POST reply\n", 'pagi.disconnected', 'client_closed');
    $body->fail(@error);
    is [$call->failure], \@error;
    ok !$ledger->is_ready;
    my $id = request('GET', '/state', 200)->{id};
    is request('POST', '/run/sales', 409)->{id}, $id, 'no second job';
    like warnings { $ledger->done({rows => [{ticket => 101}]}) }, [qr/committed/];
    is request('GET', '/state', 200)->{status}, 'committed';
};

subtest 'shutdown joins an unobserved worker even if the child fails' => sub {
    request('POST', '/run/sales', 202);
    my @incoming = qw(lifespan.startup lifespan.shutdown);
    my @sent;
    my $shutdown = $app->({type => 'lifespan', state => {}},
        sub { Future->done({type => shift @incoming}) },
        sub { push @sent, $_[0]{type}; Future->done });
    is \@sent, ['lifespan.startup.complete'];
    ok !$shutdown->is_ready;
    like warnings { $ledger->fail("worker failed\n") }, [qr/worker failed/];
    ok $shutdown->is_done;
    is $sent[-1], 'lifespan.shutdown.complete';
};

done_testing;

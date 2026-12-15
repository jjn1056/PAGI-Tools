use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Response;
use PAGI::App::URLMap;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use PAGI::App::Endpoint::SSE;
use lib 't/lib';
use PAGITest::SSE qw(sse_scope);

{
    package Local::Feed;
    use parent 'PAGI::App::Endpoint::SSE';
    use Class::Tiny qw(connect cleanup), { ended => sub { [] } };
    sub keepalive_interval { 12 }
    async sub on_connect {
        my ($self, $sse) = @_;
        return await $self->SUPER::on_connect($sse) unless $self->connect;
        await $self->connect->($sse);
    }
    async sub on_disconnect {
        my ($self, @args) = @_;
        push @{$self->ended}, \@args;
        await $self->cleanup if $self->cleanup;
    }
}

sub dispatch {
    my ($endpoint, $scope, $send) = @_;
    return $endpoint->to_app->($scope, sub { die 'unexpected request read' }, $send);
}

subtest 'an HTTP request to an SSE mount fails before on_connect' => sub {
    my ($connects, $reads, $writes) = (0, 0, 0);
    my $ep = Local::Feed->new(connect => async sub { ++$connects });
    my $app = PAGI::App::URLMap->new->mount('/chat' => $ep)->to_app;
    my $scope = {type => 'http', method => 'GET', path => '/chat',
        'pagi.connection' => PAGI::Test::ConnectionState->new};
    like dies { $app->($scope, sub { ++$reads }, sub { ++$writes })->get },
        qr/requires scope type 'sse', got 'http'/;
    is [$connects, $reads, $writes], [0, 0, 0];
};

subtest 'default start parks the app and leaves the request body alone' => sub {
    my $ep = PAGI::App::Endpoint::SSE->new;
    like dies { PAGI::App::Endpoint::SSE->to_app }, qr/endpoint instance/;
    my $scope = sse_scope();
    my @wire;
    my $app = dispatch($ep, $scope, sub { push @wire, $_[0]{type}; Future->done });
    is \@wire, ['sse.start'];
    ok !$app->is_ready;
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    ok $app->is_done;
};

subtest 'custom start orders keepalive before events and awaits cleanup' => sub {
    my $scope = sse_scope();
    my ($cleanup, $ping) = (Future->new, Future->new);
    my (@wire, $stream);
    my $ep = Local::Feed->new(cleanup => $cleanup, connect => async sub {
        ($stream) = @_;
        await $stream->start(headers => [['x-feed','builds']]);
        await $stream->send('ready');
    });
    my $app = dispatch($ep, $scope, sub {
        push @wire, $_[0];
        return $_[0]{type} eq 'sse.keepalive' ? $ping : Future->done;
    });
    is [map { $_->{type} } @wire], [qw(sse.start sse.keepalive)];
    is $wire[0]{headers}, [['x-feed','builds']];
    is $wire[1]{interval}, 12;
    $ping->done;
    is $wire[2]{data}, 'ready';
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed', 'tab closed');
    is $ep->ended, [[$stream, 'client_closed', 'tab closed']];
    ok !$app->is_ready;
    $cleanup->done;
    ok $app->is_done;
};

subtest 'decline stays HTTP, and a disconnect before start has no cleanup' => sub {
    my $ep = Local::Feed->new(connect => async sub {
        await $_[0]->decline(PAGI::Response->new(status => 204));
    });
    my @wire;
    my $app = dispatch($ep, sse_scope(), sub { push @wire, $_[0]; Future->done });
    is [map { $_->{type} } @wire], [qw(http.response.start http.response.body)];
    is $wire[0]{status}, 204;
    ok $app->is_done;
    is $ep->ended, [];

    my $peer = PAGI::Test::Client->new(app => $ep->to_app)->sse('/builds');
    isa_ok $peer, [qw(PAGI::Test::Response)];
    is $peer->status, 204;
    is $ep->ended, [];

    my $auth = Future->new;
    my $pending = Local::Feed->new(connect => sub { $auth });
    my $scope = sse_scope();
    my $wait = dispatch($pending, $scope, sub { die 'unexpected send' });
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    ok !$wait->is_ready;
    $auth->done unless $auth->is_ready;
    ok $wait->is_done;
    is $pending->ended, [];
};

subtest 'disconnect while start is pending honours the actual handshake' => sub {
    for my $started (0, 1) {
        my $ep = Local::Feed->new;
        my $scope = sse_scope();
        my $conn = $scope->{'pagi.connection'};
        my $sent = Future->new;
        my @wire;
        my $app = dispatch($ep, $scope, sub { push @wire, $_[0]{type}; $sent });
        $conn->_mark_response_started if $started;
        $conn->_mark_disconnected('client_closed');
        ok !$app->is_ready;
        $sent->done;
        ok $app->is_done;
        is scalar @{$ep->ended}, $started;
        is \@wire, ['sse.start'];
    }
};

subtest 'handler failure on a live stream waits for cleanup and preserves the error' => sub {
    my $cleanup = Future->new;
    my $ep = Local::Feed->new(cleanup => $cleanup, connect => async sub {
        await $_[0]->start;
        die "feed failed\n";
    });
    my $scope = sse_scope();
    my $app = dispatch($ep, $scope, sub { Future->done });
    ok $scope->{'pagi.connection'}->is_connected;
    is scalar @{$ep->ended}, 1;
    is [@{$ep->ended->[0]}[1,2]], [undef, undef];
    ok !$app->is_ready;
    $cleanup->done;
    is $app->failure, "feed failed\n";

    my $failed = Local::Feed->new;
    is dispatch($failed, sse_scope(), sub { Future->fail("start failed\n") })->failure, "start failed\n";
    is $failed->ended, [];
};

subtest 'keepalive failure after start still releases the stream' => sub {
    my $ep = Local::Feed->new;
    my @wire;
    my $app = dispatch($ep, sse_scope(), sub {
        push @wire, $_[0]{type};
        return $_[0]{type} eq 'sse.keepalive' ? Future->fail("ping failed\n") : Future->done;
    });
    is \@wire, [qw(sse.start sse.keepalive)];
    is scalar $app->failure, "ping failed\n";
    is scalar @{$ep->ended}, 1;
};

subtest 'cleanup follows a data send even if the subscriber leaves during middleware' => sub {
    my $scope = sse_scope();
    my $audit = Future->new;
    my $ep = Local::Feed->new(connect => async sub {
        my ($sse) = @_;
        await $sse->start;
        await $sse->send('update');
    });
    my $app = dispatch($ep, $scope, sub {
        return $_[0]{type} eq 'sse.send' ? $audit : Future->done;
    });
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    ok !$app->is_ready;
    is $ep->ended, [], 'send precedes cleanup';
    $audit->fail("audit failed\n") unless $audit->is_ready;
    is scalar $app->failure, "audit failed\n";
    is scalar @{$ep->ended}, 1;
};

subtest 'finite producer observes its close send through middleware' => sub {
    my $scope = sse_scope();
    my ($produce, $gate) = (Future->new, Future->new);
    my $ep = Local::Feed->new(connect => async sub {
        my ($sse) = @_;
        await $sse->start;
        await $produce;
        await $sse->close;
        die "after close\n";
    });
    my $app = dispatch($ep, $scope, async sub {
        my ($event) = @_;
        if ($event->{type} eq 'sse.close') {
            $scope->{'pagi.connection'}->_mark_complete;
            await $gate;
        }
    });
    $produce->done;
    ok !$app->is_ready, 'middleware is still finishing the close send';
    $gate->done;
    ok $app->is_failed;
    is scalar $app->failure, "after close\n" if $app->is_failed;
    is scalar @{$ep->ended}, 1;
};

done_testing;

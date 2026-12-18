use strict;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Utils qw(elapsed);
use Future::IO;
use PAGI::Test::Client;
use Test::Lib;
use PAGITest::LowercaseHeaders;

# The start each kind of scope sends, and a send of its own kind.
my %KIND = (
    http      => [ { type => 'http.response.start', status => 200, headers => [] },
                   { type => 'http.response.body', body => 'late', more => 1 } ],
    websocket => [ { type => 'websocket.accept' },
                   { type => 'websocket.send', text => 'late' } ],
    sse       => [ { type => 'sse.start', status => 200 },
                   { type => 'sse.send', data => 'late' } ],
);

for my $type (qw(http websocket sse)) {
    subtest "$type: a send after abort fails on a later turn" => sub {
        my %seen;
        my $app = async sub {
            my ($scope, $receive, $send) = @_;
            await $receive->() unless $type eq 'http';   # the scope's opening event
            await $send->($KIND{$type}[0]);
            $scope->{'pagi.connection'}->abort('gave up');
            my $late = $seen{late} = $send->($KIND{$type}[1]);
            $seen{settled_in_call} = $late->is_ready ? 1 : 0;
            await $late;
            $seen{returned} = 1;
        };
        my $client = PAGI::Test::Client->new(app => $app);
        if    ($type eq 'http')      { $client->get('/') }
        elsif ($type eq 'websocket') { $client->websocket('/') }
        else                         { $client->sse('/') }
        ok PAGI::Test::_Drive::drive($seen{late}, 1), 'the send settles on the loop';
        is $seen{settled_in_call}, 0, 'the send did not settle within the call';
        is [($seen{late}->failure)[1,2]], ['pagi.disconnected', 'app_abort'];
        ok !$seen{returned}, 'failed await stopped the application';
    };
}

subtest 'a delayed wrapper fails before producing another chunk' => sub {
    my (@attempted, $before, $after);
    my $app = async sub {
        my ($scope, $receive, $send) = @_;
        await $send->($KIND{http}[0]);
        my $wrapped = async sub {
            my ($n) = @_;
            push @attempted, $n;
            await $scope->{'pagi.connection'}->end_future if $n == 2;
            my $sent = $send->({ type => 'http.response.body', body => "$n", more => 1 });
            if ($n == 1) { $before = $sent } else { $after = $sent }
            await $sent;
        };
        for my $n (1 .. 3) { await $wrapped->($n) }
    };
    my $stream = PAGI::Test::Client->new(app => $app, raise_app_exceptions => 1)->stream('/');
    is $stream->receive_chunk, '1';
    is warnings { $stream->close }, [], 'no application warning on departure';
    is \@attempted, [1, 2], 'no third chunk';
    ok $before->is_done, 'settled send stays successful';
    is [($after->failure)[1,2]], ['pagi.disconnected', 'client_closed'];
    is $stream->response->body, '1', 'no late bytes';
    is $stream->response->exception, undef;
};

subtest 'a guarded timer is not warned about' => sub {
    my $raced = async sub {
        my ($scope, $receive, $send) = @_;
        await $send->({ type => 'http.response.start', status => 200, headers => [] });
        my $conn = $scope->{'pagi.connection'};
        my $end = $conn->end_future;
        for my $n (1 .. 50) {
            last unless await elapsed(sub { Future::IO->sleep(0.001) }, until => $end);
            last unless $conn->is_connected;
            await $send->({ type => 'http.response.body', body => "x\n", more => 1 });
        }
        return unless $conn->is_connected;
        await $send->({ type => 'http.response.body', body => '', more => 0 });
    };
    my $warnings = warnings {
        my $stream = PAGI::Test::Client->new(app => $raced)->stream('/');
        $stream->receive_chunk;
        $stream->close;
    };
    is $warnings, [], 'no warning';
};

subtest 'every scope reports PAGI core 0.7' => sub {
    my %version;
    my $app = async sub {
        my ($scope, $receive, $send) = @_;
        $version{ $scope->{type} } = $scope->{pagi}{version};
        await $receive->() unless $scope->{type} eq 'http';
        await $send->($KIND{ $scope->{type} }[0]);
        await $send->({ type => 'http.response.body', body => '', more => 0 }) if $scope->{type} eq 'http';
    };
    my $client = PAGI::Test::Client->new(app => $app);
    $client->get('/');
    $client->websocket('/')->close;
    $client->sse('/')->close;
    is \%version, { http => '0.7', websocket => '0.7', sse => '0.7' }, 'version 0.7';
};

done_testing;

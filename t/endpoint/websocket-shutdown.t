use v5.24;
use warnings;
use Test2::V0;
use File::Temp qw(tempdir);
use IO::Socket::INET;

BEGIN {
    plan skip_all => 'loopback server test runs on Unix' if $^O eq 'MSWin32';
    eval { require PAGI::Server; 1 } or do {
        plan skip_all => 'optional PAGI::Server is not installed'
            if $@ =~ /^Can't locate PAGI\/Server\.pm /;
        die $@;
    };
    plan skip_all => 'integration test needs PAGI::Server 0.003000'
        unless eval { PAGI::Server->VERSION('0.003000'); 1 };
}
use Future::AsyncAwait;
use IO::Async::Loop;
use IO::Async::Stream;
use Protocol::WebSocket::Frame;
use PAGI::App::Endpoint::WebSocket;
use PAGI::Lifespan;

{
    package Local::AuditedSocket;
    use parent 'PAGI::App::Endpoint::WebSocket';
    use Class::Tiny qw(entered release trace working reply);

    async sub on_receive {
        my ($self, $ws) = @_;
        die "invalid command\n" unless $self->working;
        $self->working->done;
        await $self->reply;
        await $ws->send_text('ready');
    }
    async sub on_disconnect {
        my ($self, $ws, $code) = @_;
        $self->entered->done($code);
        await $self->release;
        print { $ws->state->get('audit') } "visit ended\n" or die "audit write: $!";
        push @{$self->trace}, 'wrote audit';
    }
}

my $loop = IO::Async::Loop->new;
sub wait_for {
    my ($future, $label) = @_;
    my $bounded = Future->wait_any($future->without_cancel,
        $loop->timeout_future(after => 5));
    $loop->await($bounded);
    die "waiting for $label: " . $bounded->failure if $bounded->is_failed;
    return $bounded->get;
}

for my $mode (qw(handler_error peer_close failed_write)) {
    subtest $mode => sub {
        my $dir = tempdir(CLEANUP => 1);
        my $path = "$dir/audit.log";
        my $audit;
        my ($ended, $entered, $release) = map { Future->new } 1 .. 3;
        my (@trace, @errors, $application);
        my $lost = $mode eq 'failed_write';
        my $working = $lost ? Future->new : undef;
        my $reply_gate = Future->new;
        my $endpoint = Local::AuditedSocket->new(
            working => $working, reply => $reply_gate,
            entered => $entered, release => $release, trace => \@trace);
        my $dispatch = sub {
            my ($scope, $receive, $send) = @_;
            $scope->{'pagi.connection'}->on_end(sub { $ended->done(@_) });
            $application = $endpoint->call(@_);
            $application->on_ready(sub {
                push @trace, $application->is_failed
                    ? ($lost ? [($application->failure)[1,2]] : scalar $application->failure)
                    : 'returned';
            });
            return $application;
        };
        my $app = PAGI::Lifespan->wrap($dispatch,
            startup => sub {
                my ($state) = @_;
                open $audit, '>>', $path or die "open audit: $!";
                $state->{audit} = $audit;
            },
            shutdown => sub {
                my ($state) = @_;
                close $state->{audit} or die "audit close: $!";
                push @trace, 'closed audit';
            },
        );
        my $server = PAGI::Server->new(app => $app, host => '127.0.0.1', port => 0,
            shutdown_timeout => 10, access_log => undef, logger => sub {
                my ($record) = @_;
                push @errors, $record->{message} if $record->{level} eq 'error';
            });
        $loop->add($server);
        $server->listen->get;
        my $peer = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
            Proto => 'tcp') or die "connect: $!";
        my $upgrade = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
            . "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            . "Sec-WebSocket-Version: 13\r\n\r\n";
        print {$peer} $upgrade or die "upgrade: $!";
        my $stream = IO::Async::Stream->new(handle => $peer, on_read => sub {
            my ($stream, $bytes) = @_;
            $$bytes = '';  # Drain remaining frames after the handshake.
            return 0;
        });
        $loop->add($stream);
        my $reply = $stream->read_until("\r\n\r\n");
        like wait_for($reply, 'upgrade'), qr{^HTTP/1\.1 101 };
        my $failing = $mode eq 'handler_error';
        my $frame = Protocol::WebSocket::Frame->new(masked => 1,
            type => $failing || $lost ? 'text' : 'close',
            buffer => $failing || $lost ? 'command' : pack('n', 1001) . 'server_error');
        $stream->write($frame->to_bytes);
        if ($lost) {
            wait_for($working, 'handler entry');
            $stream->close_now;
            wait_for($ended, 'client departure');
            ok !$entered->is_ready, 'the handler still owns its work';
            $reply_gate->done;
        }
        is wait_for($entered, 'cleanup entry'), $failing ? 1011 : $lost ? 1006 : 1001;
        ok !$ended->is_ready, 'handler failed before transport end' if $failing;

        my $shutdown = $server->shutdown;
        wait_for($ended, 'connection drain');
        ok !$application->is_ready, 'application still owns cleanup';
        ok defined fileno($audit), 'lifespan resources are still open';
        $release->done;
        wait_for($shutdown, 'graceful shutdown');
        my $result = $failing ? "invalid command\n" : $lost ? ['pagi.disconnected', 'client_closed'] : 'returned';
        is \@trace, ['wrote audit', $result, 'closed audit'];
        is \@errors, [], 'no error for a peer departure' unless $failing;
        my @handler_errors = grep { /invalid command/ } @errors;
        is scalar(@handler_errors), $failing ? 1 : 0, 'server observed original handler error';
        open my $check, '<', $path or die "read audit: $!";
        is [<$check>], ["visit ended\n"], 'visit recorded exactly once';
        $stream->close_now unless $lost;
        $loop->remove($server);
    };
}
done_testing;

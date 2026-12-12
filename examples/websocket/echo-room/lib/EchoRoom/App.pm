package EchoRoom::App;

use v5.40;
use parent 'PAGI::App::Runnable';
use utf8;
use Future::AsyncAwait;
use JSON::PP qw(encode_json);
use Crypt::URandom ();
use File::Spec;
use EchoRoom;
use PAGI::Request;
use PAGI::Response;
use PAGI::Response::File;
use PAGI::Response::Text;
use PAGI::Utils qw(app_home);
use PAGI::WebSocket;

my $index_path = File::Spec->catfile(app_home(__FILE__), 'index.html');
my $cookie = 'pagi_echo_room';

sub BUILD ($self, $args) {
    $self->{rooms} = {};
    $self->{next_room} = 0;
}

sub call ($self, $scope, $receive, $send) {
    return $self->http($scope, $receive, $send) if $scope->{type} eq 'http';
    return $self->websocket($scope, $receive, $send) if $scope->{type} eq 'websocket';
    die "Unsupported scope type: $scope->{type}\n";
}

async sub websocket ($self, $scope, $receive, $send) {
    my $ws = PAGI::WebSocket->new(scope => $scope, receive => $receive, send => $send);
    my $room = $self->{rooms}{$ws->cookie($cookie) // ''};
    return await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'Open the room first'))
        unless $ws->path eq '/echo' && $room;

    my $origins = $ws->headers->get_all('origin');
    my $scheme = $ws->scheme eq 'wss' ? 'https' : 'http';
    if (@$origins && (@$origins != 1 || $origins->[0] ne "$scheme://" . $ws->uri->authority)) {
        return await $ws->deny(PAGI::Response::Text->new(status => 403, content => 'Wrong origin'));
    }
    return await $self->echo_socket($ws, $room);
}

async sub echo_socket ($self, $ws, $room) {
    await $ws->accept;
    return unless $ws->is_connected;
    # Another tab can clear the room while this handshake is pending.
    return await $ws->close(4001, 'Session cleared') if $room->cleared;

    my ($visit, $kind) = $room->add_socket($ws);
    my $id = $room->id;
    my $conn = $ws->connection;
    $conn->on_end(sub ($cause, $detail) {
        my $peer_reason = $conn->close_reason;
        my $reason = length($peer_reason // '') ? ' reason=' . encode_json($peer_reason) : '';
        warn sprintf "room=%d socket=%d disconnected code=%s cause=%s remaining=%d%s\n",
            $id, $visit, $conn->close_code // '-', $cause // 'closed',
            $room->remaining_visits($visit), $reason;
    });

    warn "room=$id socket=$visit $kind\n";
    my $ok = eval { await $self->serve_visit($ws, $room, $visit, $kind); 1 };
    my $error = $@;
    $room->remove_socket($visit);
    die $error unless $ok;
}

async sub serve_visit ($self, $ws, $room, $visit, $kind) {
    my @close;
    await $ws->connection->run_until_end(async sub {
        await $ws->keepalive(15, 10);
        return unless $ws->is_connected;
        await $ws->send_json({ type => 'welcome', room => $room->id, visit => $visit,
            kind => $kind, history => $room->history });
        while ($ws->is_connected && defined(my $text = await $ws->receive_text)) {
            if (length($text) > 500) {
                @close = (1009, 'Message too long');
                return;
            }
            await $ws->send_json({ type => 'echo', entry => $room->echo($text) });
        }
    });
    await $ws->close(@close) if $ws->is_connected;
}

async sub http ($self, $scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $rooms = $self->{rooms};
    my $token = $req->cookie($cookie) // '';
    my $method = $req->method;
    my $path = $req->path;
    my $headers = [['cache-control', 'no-store']];
    my $res;
    if ($path eq '/' && $method eq 'GET') {
        my $now = time;
        for my $key (keys %$rooms) {
            delete $rooms->{$key} if $rooms->{$key}->expired($now);
        }
        $res = PAGI::Response::File->new(
            path => $index_path,
            content_type => 'text/html; charset=utf-8',
            headers => $headers,
        );
        unless ($rooms->{$token}) {
            $token = unpack('H*', Crypt::URandom::urandom(24));
            $rooms->{$token} = EchoRoom->new(++$self->{next_room});
            $res->set_cookie($cookie, $token, httponly => 1, samesite => 'Strict',
                secure => $req->scheme eq 'https');
        }
        $rooms->{$token}->touch;
    } elsif ($path eq '/session' && $method eq 'GET') {
        $res = PAGI::Response->new(status => $rooms->{$token} ? 204 : 410, headers => $headers);
    } elsif ($path eq '/session' && $method eq 'DELETE') {
        if (my $room = delete $rooms->{$token}) {
            warn sprintf "room=%d session cleared\n", $room->id;
            await $room->clear;
        }
        $res = PAGI::Response->new(status => 204, headers => $headers);
        $res->delete_cookie($cookie);
    } else {
        $res = PAGI::Response::Text->new(status => 404, content => 'Not found');
    }
    await $res->call($scope, $receive, $send);
}

__PACKAGE__->run_if_script;

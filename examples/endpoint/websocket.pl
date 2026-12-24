#!/usr/bin/env perl
# pagi-server -Ilib --workers 1 --app examples/endpoint/websocket.pl --port 5000
# websocat ws://127.0.0.1:5000/room
# Type hello and press Enter. Open a second connection and send hello again
# to see the member count rise from 1 to 2 in the JSON reply.
# Each worker has its own members hash. Two clients on different workers
# can both see a count of 1. See "Why run one worker?" in examples/README.md.
use v5.40;
use PAGI::App::URLMap;

package Room {
    use parent 'PAGI::App::Endpoint::WebSocket';
    use Class::Tiny { members => sub { {} } };
    use Future::AsyncAwait;
    use Scalar::Util qw(refaddr);

    async sub on_connect ($self, $ws) {
        await $ws->accept;
        $self->members->{refaddr($ws)} = 1 if $ws->is_connected;
    }

    async sub on_receive ($self, $ws, $text) {
        await $ws->send_json({ echo => $text, members => scalar keys %{$self->members} });
    }

    async sub on_disconnect ($self, $ws, $code) {
        delete $self->members->{refaddr($ws)};
    }
}

my $map = PAGI::App::URLMap->new;
$map->mount('/room' => Room->new);
$map->to_app;

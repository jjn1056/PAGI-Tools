#!/usr/bin/env perl
# pagi-server -Ilib --workers 1 --app examples/lifespan/audit.pl --port 5000
# Connect with websocat ws://127.0.0.1:5000/, send a message, then disconnect.
# Stop the server and inspect the audit file named at startup.
use v5.40;
use PAGI::Lifespan;

package AuditedEcho {
    use parent 'PAGI::App::Endpoint::WebSocket';
    use Future::AsyncAwait;

    async sub on_receive ($self, $ws, $text) {
        await $ws->send_text($text);
    }

    async sub on_disconnect ($self, $ws, $code) {
        my $fh = $ws->state->get('audit');
        say {$fh} "socket closed code=$code" or die "audit write: $!";
    }
}

PAGI::Lifespan->wrap(
    AuditedEcho->new,
    startup => sub ($state) {
        die "This app needs lifespan state\n" unless defined $state;
        my $path = "audit-$$.log";
        open my $fh, '>>', $path or die "open $path: $!";
        $state->{audit} = $fh;
        warn "Writing disconnects to $path\n";
    },
    shutdown => sub ($state) {
        close $state->{audit} or die "close audit: $!";
    },
);

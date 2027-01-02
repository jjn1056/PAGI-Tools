#!/usr/bin/env perl
# pagi-server -Ilib --host 127.0.0.1 --workers 1 --app examples/middleware/session.pl
# Set PAGI_SESSION_HEADER=X-Session-ID to use a dedicated request and response field.

use v5.40;

package SessionDemo;
use parent 'PAGI::App::Endpoint::HTTP';
use Future::AsyncAwait;
use PAGI::Lifespan;
use PAGI::Middleware::Session;
use PAGI::Middleware::Session::State::Header;
use PAGI::Middleware::Session::Store::Memory;
use PAGI::Response;
use PAGI::Response::JSON;
use PAGI::Response::Text;
use PAGI::Session;

sub missing () { PAGI::Response::Text->new(status => 404, content => 'Not Found') }

sub get ($self, $req) {
    return missing() unless $req->path eq '/visits';
    my $session = PAGI::Session->from($req);
    my $visits = $session->get('visits', 0) + 1;
    $session->set(visits => $visits);
    return PAGI::Response::JSON->new(content => {
        visits => $visits,
        name   => $session->get('name', undef),
    });
}

async sub post ($self, $req) {
    my $session = PAGI::Session->from($req);
    if ($req->path eq '/name') {
        $session->set(name => await $req->text);
    } elsif ($req->path eq '/reset') {
        $session->destroy;
    } else {
        return missing();
    }
    return PAGI::Response->new(status => 204);
}

sub build_app ($header) {
    my $sessions = PAGI::Middleware::Session->new(
        store => PAGI::Middleware::Session::Store::Memory->new,
    );
    if (defined $header) {
        $sessions->state(PAGI::Middleware::Session::State::Header->new(header_name => $header));
    }
    return PAGI::Lifespan->wrap($sessions->wrap(SessionDemo->new));
}

build_app($ENV{PAGI_SESSION_HEADER});

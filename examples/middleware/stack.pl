#!/usr/bin/env perl
# pagi-server --app examples/middleware/stack.pl --port 5000
# curl http://localhost:5000/
#
# Watch stderr for one request and its response start.
#   in  outer
#   in  inner
#   app
#   out inner
#   out outer

use v5.40;
use PAGI::Response::Text;
use PAGI::Utils qw(with_middleware);

package Trace {
    use parent 'PAGI::Middleware';
    use Class::Tiny qw(name);

    sub call ($self, $scope, $receive, $send) {
        return $self->app->($scope, $receive, $send) unless $scope->{type} eq 'http';

        my $name = $self->name;
        warn "in  $name\n";
        return $self->app->($scope, $receive, sub ($event) {
            warn "out $name\n" if $event->{type} eq 'http.response.start';
            return $send->($event);
        });
    }
}

my $app = sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    warn "app\n";
    return PAGI::Response::Text->new(content => "hello\n")->call($scope, $receive, $send);
};

with_middleware(
    $app,
    Trace->new(name => 'outer'),
    Trace->new(name => 'inner'),
);

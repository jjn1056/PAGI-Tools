package PAGI::Middleware::Maintenance;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Class::Tiny qw(retry_after), {
    enabled      => 0,
    bypass_paths => sub { [] },
    bypass_ips   => sub { [] },
};
use Socket qw(AF_INET inet_pton);
use PAGI::Response::Text ();
use PAGI::Utils ();

sub BUILD {
    my ($self, $args) = @_;
    my $response = $args->{response} // PAGI::Response::Text->new(
        status => 503, content => 'Service Unavailable',
    );
    $self->{response} = PAGI::Utils::to_app($response);
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    return $self->app->($scope, $receive, $send)
        unless $scope->{type} eq 'http' && $self->_in_maintenance($scope);

    my $response = $self->{response};
    my $retry = $self->retry_after;
    return $response->($scope, $receive, $send) unless defined $retry;

    return $response->($scope, $receive, sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start') {
            my @keep = grep { lc($_->[0]) ne 'retry-after' } @{$event->{headers} // []};
            $event = { %$event, headers => [@keep, ['retry-after', "$retry"]] };
        }
        return $send->($event);
    });
}

sub _in_maintenance {
    my ($self, $scope) = @_;
    my $enabled = $self->enabled;
    $enabled = $enabled->() if ref $enabled eq 'CODE';
    return 0 unless $enabled;

    my $path = $scope->{path};
    for my $rule (@{$self->bypass_paths}) {
        return 0 if ref($rule) eq 'Regexp' ? $path =~ $rule : $path eq $rule;
    }
    if (my $client = $scope->{client}) {
        my $ip = $client->[0];
        for my $rule (@{$self->bypass_ips}) {
            return 0 if $rule =~ m{/} ? _in_cidr($ip, $rule) : $ip eq $rule;
        }
    }
    return 1;
}

sub _in_cidr {
    my ($ip, $rule) = @_;
    my ($network, $bits) = $rule =~ m{\A([0-9.]+)/([0-9]{1,2})\z} or return 0;
    return 0 if $bits > 32;
    my $base = inet_pton(AF_INET, $network) // return 0;
    my $address = inet_pton(AF_INET, $ip) // return 0;
    # Compare just the network bits, most significant first.
    return unpack("B$bits", $address) eq unpack("B$bits", $base);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::Maintenance - Serve a 503 while an HTTP application is offline

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::Maintenance;

    my $app = PAGI::Middleware::Maintenance->new(
        enabled      => sub { -e '/srv/shop/maintenance.flag' },
        bypass_paths => ['/health'],
        retry_after  => 60,
    )->wrap($shop);

=head1 DESCRIPTION

Create the flag file to put the shop into maintenance mode. The next HTTP
request gets a plain text C<503 Service Unavailable> without calling the
shop. Monitoring can still reach C</health>. Remove the file to reopen
the shop without restarting the server.

WebSocket, SSE and lifespan scopes always pass through. Requests already
running continue normally.

=head1 CONSTRUCTOR ARGUMENTS

=head2 enabled

Off by default. Pass a boolean or a subroutine called with no arguments
once per HTTP request. It must return a true or false value synchronously.
Keep this check cheap. Each worker needs to see the same flag if you
want to switch them all together.

=head2 bypass_paths

An array reference of exact paths or regular expressions. Each is matched
against the decoded C<path> at the point where you wrap the application.

    bypass_paths => ['/health', qr{\A/status/}],

=head2 bypass_ips

An array reference of exact client addresses or IPv4 CIDR ranges.
The address comes from C<< $scope->{client}[0] >>. Behind a proxy that
may be the proxy's own address. Allowing it through would let all its
clients through too. This middleware ignores forwarding headers.

    bypass_ips => ['::1', '192.0.2.0/24'],

=head2 retry_after

How many seconds the client should wait before trying again. When set,
this replaces any C<Retry-After> on the maintenance response. Otherwise
the response keeps its own headers.

=head2 response

Supply a L<PAGI::Response> or a PAGI application to answer in place of
the default message. It chooses its own status. A code reference receives
C<($scope, $receive, $send)>.

=head1 COOKBOOK

=head2 Show a custom page

    use v5.40;
    use PAGI::Middleware::Maintenance;
    use PAGI::Response::HTML;

    my $app = PAGI::Middleware::Maintenance->new(
        enabled     => $ENV{MAINTENANCE_MODE},
        retry_after => 300,
        response    => PAGI::Response::HTML->new(
            status  => 503,
            content => '<h1>Back in five minutes</h1>',
        ),
    )->wrap($shop);

=cut

package PAGI::Middleware::Stash;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';

sub call {
    my ($self, $scope, $receive, $send) = @_;
    unless ($scope->{type} eq 'lifespan' || exists $scope->{'pagi.stash'}) {
        $scope = { %$scope, 'pagi.stash' => {} };
    }
    return $self->app->($scope, $receive, $send);
}

1;

__END__

=head1 NAME

PAGI::Middleware::Stash - Give the layers inside it one shared stash

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::Stash;
    use PAGI::Utils qw(with_middleware);

    my $app = with_middleware(
        $routes,
        PAGI::Middleware::Stash->new,
        OrderLog->new,
    );

=head1 DESCRIPTION

Put Stash first so both C<OrderLog> and the routes can use L<PAGI::Stash>.
On the way in, Stash puts an empty hashref under C<pagi.stash> on a copy
of the scope. On the way out, C<OrderLog> can read the order ID the
handler stored, even if the router made another shallow copy.

Layers outside Stash never receive that copy. Moving C<OrderLog> above
Stash would leave it without the order ID.

Each HTTP request, WebSocket connection or SSE stream gets a fresh hash.
If a framework or an outer Stash already supplied one, the middleware
keeps it. Lifespan scopes pass through unchanged.

=cut

#!/usr/bin/env perl
# pagi-server --app examples/middleware/stash.pl --port 5000
# curl -i http://localhost:5000/orders/42    # 200, logs order=42
# curl -i http://localhost:5000/orders/99    # 404, logs order=-

use v5.40;
use PAGI::App::URLMap;
use PAGI::Lifespan;
use PAGI::Middleware::Stash;
use PAGI::Utils qw(with_middleware);

package Orders {
    use parent 'PAGI::App::Endpoint::HTTP';
    use PAGI::Response::Text;
    use PAGI::Stash qw(stash);

    my %orders = ('/42' => { id => 42, status => 'Ready for pickup' });

    sub get ($self, $req) {
        my $order = $orders{$req->path};
        return PAGI::Response::Text->new(status => 404, content => "No such order\n")
            unless $order;

        stash($req)->set(order_id => $order->{id});
        return PAGI::Response::Text->new(content => "$order->{status}\n");
    }
}

package OrderLog {
    use parent 'PAGI::Middleware';
    use Future::AsyncAwait;
    use PAGI::Stash qw(stash);

    async sub call ($self, $scope, $receive, $send) {
        await $self->app->($scope, $receive, $send);
        my $id = stash($scope)->get('order_id', '-');
        warn "order=$id\n";
    }
}

my $routes = PAGI::App::URLMap->new;
$routes->mount('/orders' => Orders->new);

# URLMap copies the scope. Install the stash before the logger and the map
# so the logger can see what Orders wrote on the other side of that copy.
my $app = with_middleware(
    $routes,
    PAGI::Middleware::Stash->new,
    OrderLog->new,
);

PAGI::Lifespan->wrap($app);

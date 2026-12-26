#!/usr/bin/env perl
# pagi-server -Ilib --app examples/request/conditional-get.pl --port 5000
# Watch stderr. Only the first and third requests load the menu.
# curl -i http://localhost:5000/
# curl -i -H 'If-None-Match: "menu-7"' http://localhost:5000/
# curl -i -H 'If-None-Match: "menu-6"' http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Lifespan;

package Menu {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Class::Tiny qw(revision load_soup);
    use Future::AsyncAwait;
    use PAGI::Response;
    use PAGI::Response::Text;

    async sub get ($self, $req) {
        my $revision = $self->revision;
        my $etag = qq{"menu-$revision"};
        my $headers = [etag => $etag, 'cache-control' => 'no-cache'];

        return PAGI::Response->new(status => 304, headers => $headers)
            if $req->not_modified(etag => $etag);

        my $soup = await $self->load_soup->($revision);
        return PAGI::Response::Text->new(
            headers => $headers, content => "Today's soup is $soup.\n",
        );
    }
}

# This deployment serves a known revision. A small table stands in for
# a query that loads the menu for that revision.
my %soups = (6 => 'onion', 7 => 'tomato');
my $menu = Menu->new(
    revision => 7,
    load_soup => async sub ($revision) {
        warn "Loading menu $revision\n";
        return $soups{$revision};
    },
);

PAGI::Lifespan->wrap($menu);

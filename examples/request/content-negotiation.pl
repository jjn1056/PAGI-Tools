#!/usr/bin/env perl
# pagi-server -Ilib --app examples/request/content-negotiation.pl --port 5000
# curl -i -H 'Accept: text/html' http://127.0.0.1:5000/
# curl -i -H 'Accept: application/json' http://127.0.0.1:5000/
# curl -i -H 'Accept: image/png' http://127.0.0.1:5000/
use v5.40;
use PAGI::Lifespan;

package Notes {
    use parent 'PAGI::App::Endpoint::HTTP';
    use PAGI::Response::HTML;
    use PAGI::Response::JSON;
    use PAGI::Response::Text;

    sub get ($self, $req) {
        my $type = $req->preferred_type('text/html; charset=utf-8', 'application/json');
        my @vary = (headers => [vary => 'Accept']);

        return PAGI::Response::Text->new(status => 406, content => 'Not Acceptable', @vary)
            unless defined $type;

        my $count = 2;
        return PAGI::Response::JSON->new(content => { count => $count }, @vary)
            if $type eq 'application/json';

        return PAGI::Response::HTML->new(content => "<p>$count notes</p>", @vary);
    }
}

PAGI::Lifespan->wrap(Notes->new);

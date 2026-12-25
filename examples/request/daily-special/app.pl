#!/usr/bin/env perl
# pagi-server -Ilib --host 127.0.0.1 --port 5000 --app examples/request/daily-special/app.pl
use v5.40;
use PAGI::Lifespan;

package DailySpecial {
    use parent 'PAGI::App::Endpoint::HTTP';
    use File::Spec;
    use PAGI::Utils qw(app_home);
    use PAGI::Response::File;
    use PAGI::Response::HTML;
    use PAGI::Response::JSON;
    use PAGI::Response::Text;

    my $page = PAGI::Response::File->new(path => File::Spec->catfile(app_home(__FILE__), 'index.html'));
    my ($html, $json, $v1, $v2) = (
        'text/html; charset=utf-8',
        'application/json',
        'application/vnd.example.special+json; version=1',
        'application/vnd.example.special+json; version=2',
    );
    my @offers = ($html, $json, $v1, $v2);

    sub get ($self, $req) {
        return $page if $req->path eq '/';
        return PAGI::Response::Text->new(status => 404, content => 'Not Found')
            unless $req->path eq '/special';

        my $type = $req->preferred_type(@offers);
        my @headers = (headers => [
            vary => 'Accept',
            'x-accepts-json' => $req->accepts($json) ? 'yes' : 'no',
        ]);
        return PAGI::Response::Text->new(
            status => 406, content => join("\n", 'Available formats', @offers), @headers,
        ) unless defined $type;

        my ($dish, $cents) = ('Tomato soup', 850);
        return PAGI::Response::JSON->new(
            content => {dish => $dish, price_cents => $cents}, @headers,
        ) if $type eq $json;

        return PAGI::Response::JSON->new(
            content_type => $v2, @headers,
            content => {dish => $dish, price => {cents => $cents, currency => 'USD'}},
        ) if $type eq $v2;

        my $price = sprintf '$%.2f', $cents / 100;
        return PAGI::Response::JSON->new(
            content_type => $v1, content => {dish => $dish, price => $price}, @headers,
        ) if $type eq $v1;

        return PAGI::Response::HTML->new(@headers, content => <<"HTML");
<!doctype html>
<html lang="en">
<title>Lunch menu</title>
<style>
  body { margin:0; padding:22px; color:#fff9de; background:#215343; }
  small { font: bold 11px monospace; letter-spacing:2px; }
  p { margin:12px 0 0; font:italic bold clamp(18px,6vw,23px) Georgia,serif; }
</style>
<small>LUNCH SPECIAL</small>
<p>$dish &middot; <span>$price</span></p>
</html>
HTML
    }
}

PAGI::Lifespan->wrap(DailySpecial->new);

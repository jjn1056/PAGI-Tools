#!/usr/bin/env perl
# pagi-server -Ilib --app examples/endpoint/http.pl --port 5000
# curl -i http://localhost:5000/greeting
# curl -i -d 'name=Alice' http://localhost:5000/greeting
# curl -i -X PUT http://localhost:5000/greeting
use v5.40;
use PAGI::App::URLMap;

package Greeting {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Future::AsyncAwait;
    use PAGI::Response::HTML;
    use PAGI::Response::Text;

    sub get ($self, $req) {
        return PAGI::Response::HTML->new(content => <<'HTML');
<!doctype html>
<html lang="en">
<title>Greeting</title>
<form method="post">
  <label>Your name <input name="name" required></label>
  <button>Greet</button>
</form>
</html>
HTML
    }

    async sub post ($self, $req) {
        my $name = await $req->form_param('name');
        return PAGI::Response::Text->new(content => 'Hello, ' . ($name // 'stranger'));
    }
}

my $map = PAGI::App::URLMap->new;
$map->mount('/greeting' => Greeting->new);
$map->to_app;

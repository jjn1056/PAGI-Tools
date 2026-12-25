#!/usr/bin/env perl
# pagi-server -Ilib --app examples/request/language.pl --port 5000
# curl -i http://127.0.0.1:5000/
# curl -i --compressed -H 'Accept-Language: fr, en;q=0.5' http://127.0.0.1:5000/
# curl -i -H 'Accept-Language: en-GB, fr;q=0.8' http://127.0.0.1:5000/
# curl -i -H 'Accept-Language: de' http://127.0.0.1:5000/
use v5.40;
use utf8;
use PAGI::Middleware::GZip;

package Lunch {
    use parent 'PAGI::App::Endpoint::HTTP';
    use PAGI::Response::Text;

    sub get ($self, $req) {
        my $language = $req->preferred_language('en', 'fr-CA');
        my @headers = (vary => 'Accept-Language');
        return PAGI::Response::Text->new(
            status => 406, headers => \@headers, content => "Available languages: en, fr-CA\n",
        ) unless defined $language;

        return PAGI::Response::Text->new(
            headers => [@headers, 'content-language' => $language],
            content => $language eq 'fr-CA' ? "Bon appétit !\n" : "Enjoy your meal!\n",
        );
    }
}

# Let GZip negotiate Accept-Encoding even for these tiny replies.
PAGI::Middleware::GZip->new(min_size => 0)->wrap(Lunch->new);

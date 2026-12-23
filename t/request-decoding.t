use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Request;

sub request_for {
    my (@chunks) = @_;
    my $headers = ref($chunks[0]) eq 'ARRAY' ? shift @chunks : [];
    return PAGI::Request->new(scope => { type => 'http', headers => $headers }, receive => sub {
        die 'unexpected pull' unless @chunks;
        my $chunk = shift @chunks;
        return Future->done({ type => 'http.request', body => $chunk, more => scalar @chunks });
    });
}

subtest 'standalone Request collects a body larger than 1 MiB' => sub {
    my $bytes = 'x' x (1024 * 1024 + 1);
    is length(request_for($bytes)->body->get), length($bytes);
};

subtest 'text reads the shared bytes in the declared charset' => sub {
    my $req = request_for("caf\xc3", "\xa9");
    my $fh = $req->body_handle->get;
    read $fh, my $first, 1;
    is $req->text->get, "caf\xe9", 'UTF-8 by default, split across two events';
    is tell($fh), 1, 'shared handle retains its position';
    is $req->text(strict => 1)->get, "caf\xe9", 'can decode again';
    is $req->body->get, "caf\xc3\xa9", 'original bytes remain available';
    is request_for('')->text->get, '', 'empty text';
    is request_for([['Content-Type', 'text/plain; charset="ISO-8859-1"']], "caf\xe9")
        ->text(strict => 1)->get, "caf\xe9", 'quoted Latin-1 charset';
};

subtest 'text reports decoding and receive failures separately' => sub {
    my $bad = request_for([['Content-Type', 'text/plain; charset=utf8']], "\xed\xa0\x80");
    like $bad->text->get, qr/\x{fffd}/, 'UTF-8 alias rejects encoded surrogate';
    my $error = dies { $bad->text(strict => 1)->get };
    isa_ok $error, ['PAGI::Exception::RequestBody'];
    is [$error->status_code, $error->reason], [400, 'invalid_encoding'];
    ok $error->cause, 'decoder detail retained';
    is $bad->body->get, "\xed\xa0\x80", 'strict failure preserves bytes';
    $error = dies { request_for([['Content-Type', 'text/plain; charset=unknown-example']], 'a')->text->get };
    isa_ok $error, ['PAGI::Exception::RequestBody'];
    is [$error->status_code, $error->reason], [415, 'unsupported_charset'];
    my @failure = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'extra');
    my $lost = PAGI::Request->new(scope => { type => 'http' },
        receive => sub { Future->fail(@failure) });
    is [$lost->text->failure], \@failure;
};

subtest 'is_json examines only the declared Content-Type' => sub {
    for my $case (
        [1, 'Application/JSON; charset=utf-8'], [1, 'application/problem+json'],
        [1, 'application/vnd.orders+json'], [0], [0, 'text/json'],
        [0, 'application/json-seq'], [0, 'application/*+json'], [0, 'application/+json'],
        [0, 'application/json;broken'], [0, 'application/json', 'application/json'],
    ) {
        my ($expected, @types) = @$case;
        my $req = PAGI::Request->new(scope => { type => 'http',
            headers => [map { ['Content-Type', $_] } @types] }, receive => sub { die 'unexpected pull' });
        is !!$req->is_json, !!$expected, @types ? join(', ', @types) : 'missing Content-Type';
    }
    my $req = request_for([['Content-Type', 'application/problem+json']], '{"id":42}');
    ok $req->is_json;
    is $req->json->get, { id => 42 }, 'body still available';
};

subtest 'JSON over the shared bytes' => sub {
    my $req = request_for("{\"name\":\"\xc3", "\xa9\"}");
    is $req->json->get, { name => "\xe9" }, 'split UTF-8, without a Content-Type';
    is $req->body->get, "{\"name\":\"\xc3\xa9\"}", 'raw bytes retained';
    is request_for('null')->json->get, undef, 'valid null';
    my $false = request_for('false')->json->get;
    ok defined($false) && !$false, 'false is distinct from null';
    for my $bad ('', '{broken') {
        my $error = dies { request_for($bad)->json->get };
        isa_ok $error, ['PAGI::Exception::RequestBody'];
        is [$error->status_code, $error->reason], [400, 'invalid_json'], 'safe client error' if ref $error;
        ok $error->cause, 'decoder detail available for logs' if ref $error;
    }
    my @failure = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'extra');
    my $lost = PAGI::Request->new(scope => { type => 'http' },
        receive => sub { Future->fail(@failure) });
    is [$lost->json->failure], \@failure;
    my $broken = PAGI::Request->new(scope => { type => 'http' },
        receive => sub { Future->fail('receive broke') });
    like dies { $broken->json->get }, qr/receive broke/, 'receive failure propagates';
};

{
    package Local::ObjectRequest;
    use parent 'PAGI::Request';
    use JSON::PP ();
    sub default_json_decoder { JSON::PP->new->utf8->allow_nonref(0) }
}

subtest 'per-call decoder and subclass default' => sub {
    my $bytes = '"caf' . "\xc3\xa9" . '"';
    my $reads = 0;
    my $req = Local::ObjectRequest->new(scope => {type => 'http'}, receive => sub {
        ++$reads;
        return Future->done({type => 'http.request', body => $bytes});
    });
    my $decoder = JSON::PP->new->utf8->allow_nonref;
    is $req->json(decoder => $decoder)->get, "caf\xe9", 'per-call decoder accepts a scalar';
    my $default = $req->json_decoder;
    my $error = dies { $req->json->get };
    isa_ok $error, ['PAGI::Exception::RequestBody'];
    if (ref $error) {
        is [$error->status_code, $error->reason], [400, 'invalid_json'], 'custom decoder rejection';
        ok $error->cause, 'original decoder error retained';
    }
    is $req->json(decoder => $decoder)->get, "caf\xe9", 'can decode again after default rejected input';
    is $req->json_decoder, exact_ref($default), 'default decoder is reused';
    is $reads, 1, 'all decodes share one body read';
    is $req->body->get, $bytes, 'bytes remain available';
};

subtest 'runnable examples' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $json = do './examples/request/json.pl';
    ok $json, 'JSON app loads' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $json);
    is $client->post('/', body => 'null')->content, 'null', 'JSON endpoint accepts a scalar';
    is $client->post('/', body => 'bad')->status, 400, 'invalid JSON answered as HTTP error';
    is $client->post('/', body => ('[' x 40) . '1' . (']' x 40))->status, 400,
        'example applies its configured JSON nesting limit';
    my $text = do './examples/request/text.pl';
    ok $text, 'text app loads' or die $@ || $!;
    $client = PAGI::Test::Client->new(app => $text);
    my $post = sub { $client->post('/', headers => [['content-type', $_[0]]], body => $_[1]) };
    is $post->('text/plain; charset=iso-8859-1', "caf\xe9")->json, {text => "caf\xe9"}, 'Latin-1 post';
    is $post->('application/vnd.orders+json', '{"order":42}')->json, {order => 42}, 'vendor JSON post';
    is $post->('text/plain', "\xff")->status, 400, 'strict text endpoint';
    is $post->('application/octet-stream', 'bytes')->status, 415, 'unsupported media type';
    is $post->('text/plain', 'x' x 65_537)->status, 413, 'body limit applies to text';
    my $app = do './examples/request/ndjson.pl';
    ok $app, 'NDJSON app loads' or die $@ || $!;
    $client = PAGI::Test::Client->new(app => $app);
    is $client->post('/', body => "\"yes\"\r\nnull\n\"no\"\n")->json,
        {yes => 1, no => 1, abstain => 1}, 'complete batch tallied';
    is $client->post('/', body => "\"yes\"\n[bad\n")->status, 400, 'bad record rejected';
    is $client->post('/', body => "\"yes\"")->status, 400, 'missing final newline rejected';
    is $client->post('/', body => "null\r \n")->status, 400, 'CR only allowed before LF';
    is $client->post('/', body => 'x' x 65537)->status, 413, 'unterminated oversized record rejected';
    is $client->post('/', body => '')->json, {yes => 1, no => 1, abstain => 1}, 'failed batches left no votes';
    my $gate = Future->new;
    my @records;
    my $reader = request_for("nu", "ll\n0\n\"\xc3", "\xa9\"\n")->body_stream;
    my $work = MyApp::NDJSON->each($reader, sub {
        push @records, $_[0];
        return @records == 1 ? $gate : Future->done;
    });
    is \@records, [undef], 'null delivered before pending callback';
    ok !$work->is_ready, 'reader waits for callback';
    $gate->done;
    $work->get;
    is \@records, [undef, 0, "\xe9"], 'split and coalesced records decoded in order';
};
done_testing;

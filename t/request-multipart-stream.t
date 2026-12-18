use v5.24;
use warnings;
use Test2::V0;
use Future;
use Digest::SHA ();
use PAGI::Request;

my $boundary = 'T:42';
my $type = qq{multipart/form-data; boundary="$boundary"};
my $file = "A\0\xff\r\n0";
my $first = "--$boundary\r\nContent-Disposition: form-data; name=title\r\n\r\nHello";
my $second = qq{\r\n--$boundary\r\nContent-Disposition: form-data; name="doc"; filename="Report.TXT"\r\n\r\n};
my $closing = "\r\n--$boundary--\r\n";
my $body = $first . $second . $file . $closing;

sub request {
    my ($content_type, $receive) = @_;
    my $headers = defined $content_type ? [['content-type', $content_type]] : [];
    return PAGI::Request->new(scope => {type => 'http', headers => $headers}, receive => $receive);
}

sub chunks {
    my @chunks = @_;
    return sub {
        die 'extra receive' unless @chunks;
        my $bytes = shift @chunks;
        return Future->done({type => 'http.request', body => $bytes, more => !!@chunks});
    };
}

sub read_part {
    my ($part) = @_;
    my $bytes = '';
    while (defined(my $chunk = $part->next_chunk->get)) { $bytes .= $chunk }
    return $bytes;
}

subtest 'field and file across receive layouts' => sub {
    for my $receive (chunks($body), chunks(split //, $body)) {
        my $parts = request($type, $receive)->multipart_stream;
        my $part = $parts->next->get;
        is [$part->name, $part->filename, !!$part->is_file], ['title', undef, !!0];
        is read_part($part), 'Hello';
        $part = $parts->next->get;
        is [$part->name, $part->filename, !!$part->is_file], ['doc', 'Report.TXT', !!1];
        is read_part($part), $file;
        is $parts->next->get, undef;
        is $parts->next->get, undef, 'stable EOF';
    }
};

subtest 'skipping and pull backpressure' => sub {
    my $pending = Future->new;
    my $prefix = 'abc' x 100;
    my @events = (Future->done({type => 'http.request', body => $first.$second.$prefix."\r\n--T", more => 1}), $pending);
    my $calls = 0;
    my $parts = request($type, sub { ++$calls; shift(@events) // die 'extra receive' })->multipart_stream;
    is $calls, 0, 'claim is lazy';
    my $old = $parts->next->get;
    my $part = $parts->next->get;
    is $old->next_chunk->get, undef, 'unread old part is exhausted';
    my $read = $part->next_chunk;
    ok $read->is_done, 'file bytes available before the split closing boundary arrives';
    my $got = $read->get;
    ok length($got), 'delivered a nonempty chunk';
    is $calls, 1, 'no read ahead';
    my $tail = $part->next_chunk;
    ok !$tail->is_ready, 'split boundary waits for the next receive';
    is $calls, 2, 'one outstanding pull';
    $pending->done({type => 'http.request', body => ":42--\r\n"});
    is $got . ($tail->get // '') . read_part($part), $prefix;
    is $parts->next->get, undef;
    is $calls, 2;
};

subtest 'Content-Disposition metadata' => sub {
    for my $case (
        ['form-data; name="semi;colon"; filename="a\\"b.txt"', 'semi;colon', 'a"b.txt'],
        ['form-data; name=x; filename=""', 'x', ''],
        ["form-data; name=x; filename*=UTF-8''x", 'x', undef],
        ['form-data; name=foo; filename="x" junk', undef, undef],
    ) {
        my ($header, $name, $filename) = @$case;
        my $parts = request($type, chunks("--$boundary\r\nContent-Disposition: $header\r\n\r\n".$closing))->multipart_stream;
        my $part = $parts->next->get;
        is [$part->name, $part->filename, !!$part->is_file], [$name, $filename, defined $filename];
        is read_part($part), '';
        is $parts->next->get, undef;
    }
};

subtest 'validate before claiming and claim only once' => sub {
    for my $case ([undef, 415], ['text/plain', 415], ['multipart/form-data', 400],
        ['multipart/form-data; boundary=""', 400], ['multipart/form-data; boundary="bad space"', 400]) {
        my ($header, $status) = @$case;
        my $req = request($header, sub { die 'unexpected receive' });
        my $e = dies { $req->multipart_stream };
        isa_ok $e, ['PAGI::Exception::RequestBody'];
        is [$e->status_code, $e->reason], [$status, $status == 415 ? 'unsupported_media_type' : 'invalid_multipart'];
        ok $req->body_stream, 'channel available after rejection';
    }
    my $req = request($type, chunks($body));
    like dies { $req->multipart_stream(max_part => 1) }, qr/Unknown options to multipart_stream: max_part/;
    $req->multipart_stream;
    like dies { $req->body->get }, qr/claimed/;
    like dies { $req->multipart_stream }, qr/claimed/;
    $req = request($type, chunks($body));
    $req->body_handle->get;
    like dies { $req->multipart_stream }, qr/claimed/;
};

subtest 'the affected part read fails while the file is still arriving' => sub {
    my $pending = Future->new;
    my @reads = (Future->done({type => 'http.request', body => $first.$second.('x' x 512), more => 1}), $pending);
    my $parts = request($type, sub { shift(@reads) // die 'extra receive' })->multipart_stream;
    $parts->next->get;
    my $part = $parts->next->get;
    ok length($part->next_chunk->get), 'file bytes arrived';
    my $next = $part->next_chunk;
    ok !$next->is_ready;
    my @failure = ("read failed\n", 'pagi.disconnected', 'client_closed', 'extra');
    $pending->fail(@failure);
    is [$next->failure], \@failure;
    is [$part->next_chunk->failure], \@failure;
    is [$parts->next->failure], \@failure;
};

subtest 'HTTP completion and failures' => sub {
    is request($type, chunks(''))->multipart_stream->next->get, undef, 'normal empty body';
    for my $before ('', $first, $body) {
        my @failure = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'extra');
        my @events = (Future->done({type => 'http.request', body => $before, more => 1}),
            Future->fail(@failure));
        my $parts = request($type, sub { shift(@events) // die 'extra receive' })->multipart_stream;
        my $next = $parts->next;
        $next = $parts->next while $next->is_done && defined $next->get;
        is [$next->failure], \@failure, 'the HTTP read must finish even after the closing boundary';
        is [$parts->next->failure], \@failure, 'same failure on the next pull';
    }
    my $final = Future->new;
    my @events = (Future->done({type => 'http.request', body => $body, more => 1}), $final);
    my $parts = request($type, sub { shift(@events) // die 'extra receive' })->multipart_stream;
    $parts->next->get;
    my $doc = $parts->next->get;
    is read_part($doc), $file, 'part can finish before HTTP input does';
    my $end = $parts->next;
    ok !$end->is_ready, 'closing boundary alone does not finish the request';
    $final->done({type => 'http.request', body => '', more => 0});
    is $end->get, undef, 'separate final HTTP event confirms completion';

    for my $bad ($first, 'garbage', $first.$closing.'invalid epilogue') {
        my $parts = request($type, chunks($bad))->multipart_stream;
        my $error = dies { 1 while defined $parts->next->get };
        isa_ok $error, ['PAGI::Exception::RequestBody'];
        is [$error->status_code, $error->reason], [400, 'invalid_multipart'];
        is dies { $parts->next->get }, exact_ref($error), 'sticky parser failure';
    }
};

sub part_limit_error {
    return object {
        prop blessed => 'PAGI::Exception::RequestBody';
        call status_code => 413;
        call reason => 'too_many_parts';
    };
}

subtest 'default and zero part limits' => sub {
    my $field = "--$boundary\r\nContent-Disposition: form-data; name=x\r\n\r\n\r\n";
    my $end = "--$boundary--\r\n";
    my $parts = request($type, chunks(($field x 1000) . $end))->multipart_stream;
    my $count = 0;
    ++$count while defined $parts->next->get;
    is $count, 1000;
    $parts = request($type, chunks(($field x 1001) . $end))->multipart_stream;
    is dies { $parts->next->get }, part_limit_error(), 'first pull detects excess in one receive';

    $parts = request($type, chunks(''))->multipart_stream(max_parts => 0);
    is $parts->next->get, undef;
    $parts = request($type, chunks($field . $end))->multipart_stream(max_parts => 0);
    is dies { $parts->next->get }, part_limit_error(), 'one empty field counts';
};

subtest 'wire parts count once, including skipped bodies' => sub {
    my $unnamed = "\r\n--$boundary\r\nContent-Type: text/plain\r\n\r\n";
    my $mixed = "$first\r\n$first$second$file$unnamed$closing";
    for my $layout ([$mixed], [split //, $mixed]) {
        my $parts = request($type, chunks(@$layout))->multipart_stream(max_parts => 4);
        my @names;
        while (my $part = $parts->next->get) { push @names, $part->name }
        is \@names, ['title', 'title', 'doc', undef];
        $parts = request($type, chunks(@$layout))->multipart_stream(max_parts => 3);
        is dies { 1 while defined $parts->next->get }, part_limit_error();
    }
    my $single_file = substr($second, 2) . $file . $closing;
    my $parts = request($type, chunks(split //, $single_file))->multipart_stream(max_parts => 1);
    is read_part($parts->next->get), $file;
    is $parts->next->get, undef;
};

subtest 'part limit during a pending chunk read' => sub {
    my $pending = Future->new;
    my @events = (Future->done({type => 'http.request', body => $first, more => 1}), $pending);
    my $calls = 0;
    my $parts = request($type, sub { ++$calls; shift(@events) // die 'extra receive' })->multipart_stream(max_parts => 1);
    my $part = $parts->next->get;
    my $read = $part->next_chunk;
    $read = $part->next_chunk while $read->is_done && defined $read->get;
    ok !$read->is_ready, 'waiting for the second receive';
    $pending->done({type => 'http.request', body => $second . $file . $closing});
    my $error = dies { $read->get };
    is $error, part_limit_error();
    if ($error) {
        is dies { $parts->next->get }, exact_ref($error);
        is dies { $part->next_chunk->get }, exact_ref($error);
    }
    is $calls, 2;
};

subtest 'runnable upload digest example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/request/multipart-stream.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $reply = $client->post('/', headers => [['content-type', $type]], body => $body);
    is $reply->status, 200;
    is $reply->json, {bytes => length($file), sha256 => Digest::SHA::sha256_hex($file)};
    my $csv = "name,qty\npear,2\n";
    for my $case (['text/csv', $csv], ['application/x-www-form-urlencoded', 'doc=name%2Cqty%0Apear%2C2%0A']) {
        my ($media_type, $payload) = @$case;
        my $response = $client->post('/', headers => [['content-type', $media_type]], body => $payload);
        is $response->json, {bytes => length($csv), sha256 => Digest::SHA::sha256_hex($csv)}, $media_type;
    }
    my $extra = $client->post('/', headers => [['content-type', $type]], body => "$first\r\n$body");
    is $extra->status, 413, 'endpoint accepts up to two parts';
};

subtest 'read a title and stream each document example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/request/multipart-parts.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $post = sub { $client->post('/', headers => [['content-type', $type]], body => $_[0]) };
    my $empty_doc = substr($second, 2);
    my $title = $first =~ s/Hello\z/caf\xc3\xa9/r;
    my $reply = $post->($empty_doc . "\r\n" . $title . $second . $file . $closing);
    is $reply->status, 200;
    is $reply->json, {title => "caf\x{e9}", documents => [
        {bytes => 0, sha256 => Digest::SHA::sha256_hex('')},
        {bytes => length($file), sha256 => Digest::SHA::sha256_hex($file)},
    ]}, 'text field between two files, including an empty one';
    is $post->($first . ('x' x 252) . $closing)->status, 413, 'title exceeds 256 bytes';
};

done_testing;

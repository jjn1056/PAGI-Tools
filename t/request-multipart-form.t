use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Request;
use File::Temp ();

use lib 't/lib';
use PAGITest::TempfileRequest ();

my $type = 'multipart/form-data; boundary=test';
sub part {
    my ($params, $bytes, @headers) = @_;
    return join("\r\n", '--test', "Content-Disposition: form-data$params", @headers, '', $bytes, '');
}
my $end = "--test--\r\n";
my $wire = part('; name=tag', 'x+%20') . part('; name=tag', 'two')
    . part('; name=avatar; filename=""', '') . part('; name=avatar; filename=a.bin', "\0\xffz",
        'Content-Type: Text/Plain; charset=UTF-8') . $end;
sub req {
    my ($wire, %opts) = @_;
    my $class = delete $opts{class} // 'PAGI::Request';
    my $ct = delete $opts{type} // $type;
    my $receive = delete $opts{receive} // sub {
        die 'extra receive' unless defined $wire;
        my $body = $wire; undef $wire;
        return Future->done({type => 'http.request', body => $body});
    };
    return $class->new(scope => {type => 'http', headers => [['content-type', $ct]]},
        receive => $receive, %opts);
}

subtest 'fields, files and shared upload handles' => sub {
    for my $class ('PAGI::Request', 'PAGITest::TempfileRequest') {
        my $dir = File::Temp->newdir;
        my $req = req($wire, class => $class);
        $req->{temp_options} = [DIR => "$dir"];
        my $form = $req->form_params->get;
        is [$form->get_all('tag')], ['x+%20', 'two'];
        my @files = $req->uploads->get->get_all('avatar');
        is $files[0]->filename, '';
        is $files[0]->size, 0;
        is $files[0]->bytes->get, '';
        my $file = $req->upload('avatar')->get;
        is $file, exact_ref($files[1]);
        is [$file->filename, $file->content_type, $file->size], ['a.bin', 'text/plain', 3];
        like dies { $req->body->get }, qr/claimed/;
        undef $req; undef @files;
        my $a = $file->fh->get;
        is tell($a), 0;
        is read($a, my $byte, 1), 1;
        is $byte, "\0";
        my $b = $file->fh->get;
        is $b, exact_ref($a), 'later calls return the same handle';
        is tell($b), 1, 'getting the handle leaves the cursor alone';
        is $file->bytes->get, "\0\xffz";
        is tell($b), 1, 'bytes preserves the cursor';
        undef $file;
        is read($b, my $tail, 10), 2, 'handle outlives upload';
        is $tail, "\xffz";
        ok seek($a, 0, 0);
        is read($b, my $all, 10), 3, 'explicit rewind affects both references';
        is $all, "\0\xffz";
        undef $a;
        undef $b;
        is [glob("$dir/*")], [];
    }
};

subtest 'live parts and collected uploads expose their own headers' => sub {
    my $body = part('; name=orders; filename=orders.csv', 'id,qty',
        'Content-Type: Text/CSV; charset=windows-1252', 'X-Tag: first', 'X-Tag: second') . $end;
    my $parts = req($body)->multipart_stream;
    my $part = $parts->next->get;
    my $upload = req($body)->upload('orders')->get;
    for my $file ($part, $upload) {
        is $file->content_type, 'text/csv';
        isa_ok $file->headers, ['PAGI::Headers'];
        is $file->headers->content_type_parameters->{charset}, 'windows-1252';
        is $file->headers->get_all('x-tag'), ['first', 'second'];
    }
};

subtest 'one collection waits for HTTP EOF' => sub {
    for my $first (qw(upload form)) {
        my $pending = Future->new;
        my @events = (Future->done({type=>'http.request', body=>$wire, more=>1}), $pending);
        my $r = req(undef, receive => sub { shift(@events) // die 'extra receive' });
        my ($a,$b);
        if ($first eq 'upload') { $a=$r->upload('avatar'); $b=$r->form_param('tag') }
        else { $b=$r->form_param('tag'); $a=$r->upload('avatar') }
        ok !$a->is_ready && !$b->is_ready;
        $pending->done({type=>'http.request'});
        is $a->get->size, 3;
        is $b->get, 'two';
    }
};

subtest 'limits, view errors and ownership' => sub {
    my $r=req(part('; name=""', "\xff+") . $end);
    is dies { $r->form_params(strict=>1)->get }->reason, 'invalid_encoding';
    is $r->form_param('', strict=>1,raw=>1)->get, "\xff+";
    is $r->form_param('')->get, "\x{fffd}+";
    is dies { $r->form_params(max_fields=>0)->get }->reason, 'too_many_fields';
    ok $r->uploads->get;
    my $unnamed = part('', 'ignored');
    ok req(($unnamed x 1000).$end)->uploads->get;
    is dies { req(($unnamed x 1001).$end)->uploads->get }->reason, 'too_many_parts';
    $r=req('ok', type=>'text/plain');
    is $r->upload('avatar')->get, undef;
    is $r->body->get, 'ok';
    $r=req($wire); $r->multipart_stream;
    like dies { $r->uploads->get }, qr/claimed/;
};

subtest 'disconnect and cancellation release unpublished tempfiles' => sub {
    for my $cancel (0,1) {
        my $dir = File::Temp->newdir;
        my $pending = Future->new;
        my $partial = part('; name=avatar; filename=done', 'abcd') .
            "--test\r\nContent-Disposition: form-data; name=avatar; filename=pending\r\n\r\n" . ('x' x 512);
        my @events = (Future->done({type=>'http.request', body=>$partial, more=>1}), $pending);
        my $r=req(undef, class=>'PAGITest::TempfileRequest', receive=>sub { shift(@events) // die 'extra receive' });
        $r->{temp_options} = [DIR => "$dir"];
        my $a=$r->uploads; my $b=$r->form_params;
        my @tempfiles = glob("$dir/*");
        is scalar(@tempfiles), 2, 'one completed file and one partial file';
        if ($cancel) { $b->cancel; ok $pending->is_cancelled }
        else {
            my @failure = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'extra');
            $pending->fail(@failure);
            is [$a->failure], \@failure, 'uploads retain the receive failure';
            is [$b->failure], \@failure, 'form parameters see the same failure';
            is [$r->upload('avatar')->failure], \@failure, 'a later upload lookup fails too';
        }
        ok $a->is_ready && $b->is_ready;
        ok dies { $r->uploads->get };
        is [glob("$dir/*")], [];
    }
};
subtest 'part media types and file storage failures' => sub {
    for my $headers ([], ['Content-Type: broken'], ['Content-Type: a/b', 'Content-Type: b/c']) {
        my $req = req(part('; name=file; filename=x', 'abc', @$headers) . $end);
        is $req->upload('file')->get->content_type, undef;
    }
    my $dir = File::Temp->newdir;
    my $req = req($wire, class => 'PAGITest::TempfileRequest');
    $req->{temp_options} = [DIR => "$dir/missing"];
    my $error = dies { $req->uploads->get };
    like $error, qr/missing/, 'failed to create file';
    is dies { $req->form_params->get }, $error, 'all views see original storage failure';
};

subtest 'profile example' => sub {
    skip_all 'example uses Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    require Digest::SHA;
    my $app = do './examples/request/profile-upload.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $reply = $client->post('/', headers => [['content-type', $type]],
        body => part('; name=display_name', 'Pat') . $wire);
    is $reply->status, 200;
    is $reply->json, { display_name => 'Pat', avatar => {
        size => 3, declared_type => 'Text/Plain; charset=UTF-8', sha256 => Digest::SHA::sha256_hex("\0\xffz"),
    }};
};
done_testing;

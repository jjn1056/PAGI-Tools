use v5.24;
use warnings;
use Test2::V0;
use Future;
use File::Temp ();
use File::Copy ();
use PAGI::Request;
use lib 't/lib';
use PAGITest::TempfileRequest ();

{
    package Local::Request;
    use parent 'PAGI::Request';
    sub store_body {
        my ($self, $reader, $part) = @_;
        ++$self->{made};
        return PAGITest::TempfileRequest::store_body($self, $reader, $part)
            if $self->{temp_options};
        return $self->SUPER::store_body($reader, $part);
    }
}

sub request {
    my (%args) = @_;
    return Local::Request->new(scope => {type => 'http'}, %args);
}

sub bytes_from {
    my ($fh) = @_;
    local $/;
    return scalar readline $fh;
}

my $bytes = "\x00\xff\r\n0";
subtest 'choose read size when asking for bytes' => sub {
    require PAGI::Request::Upload;
    my $pulls = 0;
    my $req = request(receive => sub {
        ++$pulls;
        return Future->done({type => 'http.request', body => $bytes});
    });
    my @sizes;
    my $read = \&PAGI::Utils::_read_handle_bytes;
    no warnings 'redefine';
    local *PAGI::Utils::_read_handle_bytes = sub {
        push @sizes, $_[1];
        return $read->(@_);
    };

    like dies { $req->body(read_size => 0)->get }, qr/read_size/;
    is $pulls, 0, 'invalid option leaves the input available';
    my $body = $req->body(read_size => 2);
    is $body->get, $bytes;
    is $req->body(read_size => 3), exact_ref($body), 'cached body reuses the first read';
    is $pulls, 1;

    my $fh = $req->body_handle->get;
    seek($fh, 1, 0) or die $!;
    my $upload = PAGI::Request::Upload->new(fh => $fh);
    like dies { $upload->bytes(read_size => -1)->get }, qr/read_size/;
    is $upload->bytes(read_size => 1)->get, $bytes;
    is $upload->bytes->get, $bytes;
    is tell($fh), 1;
    is \@sizes, [2, 1, 128 * 1024], 'per-call sizes and default used for actual reads';
};

subtest 'default handle protects the buffered bytes' => sub {
    my $req = request(receive => sub { Future->done({type => 'http.request', body => $bytes}) });
    my $fh = $req->body_handle->get;
    {
        no warnings 'io';
        ok !print({$fh} 'X'), 'memory handle is read-only';
    }
    is $req->body->get, $bytes, 'body retains the received bytes';
};

for my $store (qw(memory tempfile)) {
    subtest "$store readers share one upload" => sub {
        my $last = Future->new;
        my @events = (Future->done({type => 'http.request', body => "\0\xff", more => 1}), $last);
        my $req = request(receive => sub { shift(@events) // die 'extra receive' });
        $req->{temp_options} = [TMPDIR => 1] if $store eq 'tempfile';
        ok !$req->{made}, 'lazy storage';
        my ($a, $b) = map { $req->body_handle } 1..2;
        is $a, exact_ref($b), 'shared handle Future';
        ok !$_->is_ready, 'pending until EOF' for ($a, $b);
        is $req->{made}, 1, 'hook ran once';
        like dies { $req->body_stream }, qr/claimed/, 'live stream already claimed';
        $last->done({type => 'http.request', body => "\r\n0"});
        my $first = $a->get;
        is read($first, my $prefix, 1), 1, 'first reader advances';
        my $body = $req->body;
        is $body, exact_ref($req->body), 'shared byte Future';
        is $body->get, $bytes, 'all bytes after a partial handle read';
        is tell($first), 1, 'body preserves reader position';
        my $reader = $req->body_handle->get;
        is $reader, exact_ref($first), 'same handle on later calls';
        is tell($reader), 1, 'same cursor';
        is fileno($reader), -1, 'scalar-backed filehandle' if $store eq 'memory';
        ok seek($reader, 0, 0), 'seekable';
        undef $req;
        undef $_ for $a, $b, $body, $last;
        is bytes_from($reader), $bytes, 'reader survives request';
        if ($store eq 'tempfile') {
            ok fileno($reader) >= 0, 'real file descriptor';
            seek $reader, 0, 0 or die $!;
            my $copy = File::Temp->new;
            ok File::Copy::copy($reader, $copy), 'File::Copy accepts disk-backed reader';
            seek $copy, 0, 0 or die $!;
            is bytes_from($copy), $bytes, 'copied exact bytes';
        }
        my $empty = request(receive => sub { Future->done({type => 'http.request'}) });
        $empty->{temp_options} = [TMPDIR => 1] if $store eq 'tempfile';
        my $empty_handle = $empty->body_handle->get;
        is read($empty_handle, my $out, 1), 0, 'empty body has an EOF reader';
        is $empty->body->get, '', 'empty byte string';
    };
}

subtest 'claiming the live stream skips storage' => sub {
    my $req = request(receive => sub { die 'unexpected read' });
    $req->body_stream;
    like dies { $req->body_handle->get }, qr/claimed/, 'live consumer owns the body';
    ok !$req->{made}, 'live mode needs no buffer';
};

subtest 'body and handle share an in-progress upload' => sub {
    for my $first (qw(body body_handle)) {
        my $last = Future->new;
        my $pulls = 0;
        my $req = request(receive => sub { ++$pulls; return $last });
        my $pending = $req->$first;
        my $body = $req->body;
        my $handle = $req->body_handle;
        ok !$pending->is_ready, "$first waits for the upload";
        $last->done({type => 'http.request', body => $bytes});
        is $body->get, $bytes, 'byte reader sees the whole upload';
        is bytes_from($handle->get), $bytes, 'handle starts at zero';
        is $pulls, 1, 'one receive for both callers';
    }
};

{
    package Local::StorageRequest;
    use parent 'PAGI::Request';
    use Future::AsyncAwait;
    async sub store_body {
        my ($self, $reader, $part) = @_;
        die 'unexpected part' if defined $part;
        while (defined(my $chunk = await $reader->next_chunk)) {
            await $self->{write};
            $self->{data} .= $chunk;
        }
        await $self->{finish};
        open my $fh, '<:raw', \$self->{data} or die $!;
        return $fh;
    }
}

sub storage_request {
    my ($receive, %args) = @_;
    my $req = Local::StorageRequest->new(scope => {type => 'http'}, receive => $receive, %args);
    $req->{data} = '';
    $req->{write} = Future->new;
    $req->{finish} = Future->new;
    return $req;
}

subtest 'custom storage controls collection and supplies the shared handle' => sub {
    my $pulls = 0;
    my $req = storage_request(sub {
        ++$pulls;
        return Future->done({type => 'http.request', body => $pulls == 1 ? 'a' : 'bc', more => $pulls == 1});
    });
    my $handle = $req->body_handle;
    is $pulls, 1, 'pending write holds the next receive';
    $req->{write}->done;
    is $pulls, 2;
    ok !$handle->is_ready, 'handle waits for finalization';
    $req->{finish}->done;
    my $fh = $handle->get;
    read($fh, my $prefix, 2);
    is $prefix, 'ab';
    is $req->body->get, 'abc';
    is tell($fh), 2;
};

subtest 'storage errors' => sub {
    my $receive = sub { Future->done({type => 'http.request', body => 'abc'}) };
    for my $stage (qw(write finish)) {
        my $req = storage_request($receive);
        my $body = $req->body;
        my $handle = $req->body_handle;
        $req->{write}->done if $stage eq 'finish';
        $req->{$stage}->fail("failed $stage");
        like dies { $_->get }, qr/failed $stage/ for ($body, $handle);
    }

};

subtest 'cancel while storage is writing' => sub {
    my $pulls = 0;
    my $req = storage_request(sub {
        ++$pulls;
        die 'unexpected receive' if $pulls > 1;
        return Future->done({type => 'http.request', body => 'a', more => 1});
    });
    my $body = $req->body;
    my $handle = $req->body_handle;
    $body->cancel;
    ok $req->{write}->is_cancelled;
    ok $handle->is_cancelled || $handle->is_failed;
    is $pulls, 1;
};

sub files_in {
    my ($dir) = @_;
    opendir my $dh, "$dir" or die $!;
    return [sort grep { $_ ne '.' && $_ ne '..' } readdir $dh];
}

subtest 'tempfile stores exact octets with a caller output separator' => sub {
    my $req = request(receive => sub { Future->done({type => 'http.request', body => $bytes}) });
    $req->{temp_options} = [TMPDIR => 1];
    my $got;
    { local $\ = '!'; $got = $req->body->get }
    is $got, $bytes, 'octets are unchanged';
};

subtest 'JSON and a tempfile reader' => sub {
    my $bytes = qq({"name":"caf\xc3\xa9"});
    my $req = request(receive => sub { Future->done({type => 'http.request', body => $bytes}) });
    $req->{temp_options} = [TMPDIR => 1];
    my $fh = $req->body_handle->get;
    read($fh, my $prefix, 2);
    is $req->json->get, {name => "caf\xe9"}, 'decoder reads the entire tempfile';
    is tell($fh), 2, 'existing reader position preserved';
    is $req->body->get, $bytes, 'raw bytes preserved after JSON';
};

subtest 'tempfile lifetime' => sub {
    my $dir = File::Temp->newdir;
    local @ENV{qw(TMPDIR TMP TEMP)} = ("$dir") x 3;
    for my $end (qw(cancel_handle cancel_body disconnect receive)) {
        my $last = Future->new;
        my @events = (Future->done({type => 'http.request', body => 'abc', more => 1}), $last);
        my $req = request(receive => sub { shift(@events) // die 'extra receive' });
        $req->{temp_options} = [TMPDIR => 1];
        my $reader = $req->body_handle;
        my $body = $req->body;
        is scalar(@{files_in($dir)}), 1, 'in-progress upload has temporary storage';
        if ($end eq 'cancel_handle' || $end eq 'cancel_body') {
            my $cancel = $end eq 'cancel_handle' ? $reader : $body;
            $cancel->cancel;
            ok $last->is_cancelled, "$end stops receive";
            for my $waiter ($reader, $body) {
                ok $waiter->is_failed || $waiter->is_cancelled, "$end settles the waiter";
            }
        } else {
            my @failure = $end eq 'disconnect'
                ? ("upload interrupted\n", 'pagi.disconnected', 'client_closed', 'extra')
                : ("receive failed\n", 'read.failed');
            $last->fail(@failure);
            is [$reader->failure], \@failure, 'handle reader preserves the failure';
            is [$body->failure], \@failure, 'byte reader sees the same failure';
            is [$req->body->failure], \@failure, 'a retry still fails';
        }
        is files_in($dir), [], "$end releases the partial file even while Request lives";
    }
    my $req = request(receive => sub { Future->done({type => 'http.request', body => 'abc'}) });
    $req->{temp_options} = [TMPDIR => 1];
    my $reader = $req->body_handle->get;
    undef $req;
    is bytes_from($reader), 'abc', 'tempfile reader outlives Request';
    undef $reader;
    is files_in($dir), [], 'last owner released the finished file';
};

subtest 'buffer creation failure' => sub {
    my $req = request(receive => sub { die 'unexpected receive' });
    my $dir = File::Temp->newdir;
    $req->{temp_options} = [DIR => "$dir/missing"];
    my $error = dies { $req->body_handle->get };
    like $error, qr/missing/, 'temporary file creation failed';
    is dies { $req->body->get }, $error;
    is $req->{made}, 1, 'collection failure cached';
};

subtest 'copy upload example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    require Digest::SHA;
    my $dir = File::Temp->newdir;
    local $ENV{PAGI_UPLOAD_DIR} = "$dir";
    my $app = do './examples/request/body-handle.pl';
    ok $app, 'upload app loads' or die $@ || $!;
    my $reply = PAGI::Test::Client->new(app => $app)->post('/', body => $bytes);
    is $reply->status, 201, 'saved upload';
    my $info = $reply->json;
    is $info->{sha256}, Digest::SHA::sha256_hex($bytes), 'sha256 of original bytes';
    is files_in($dir), [$info->{id}], 'one server-named destination';
    open my $stored, '<:raw', "$dir/$info->{id}" or die $!;
    is bytes_from($stored), $bytes, 'rewound handle copied original bytes';
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future;
use IO::Handle ();
use PAGI::App::WrapPSGI;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::TrustedHosts;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;

sub http {
    return { type => 'http', method => 'POST', path => '/', headers => [],
        http_version => '1.1', scheme => 'http', query_string => '',
        'pagi.connection' => PAGI::Test::ConnectionState->new, @_ };
}

sub chunk { Future->done({ type => 'http.request', body => $_[0], more => $_[1] // 0 }) }
sub bridge { PAGI::App::WrapPSGI->new(psgi_app => $_[0]) }
sub client { PAGI::Test::Client->new(app => bridge($_[0]), lowercase_headers => 1) }

like dies { PAGI::App::WrapPSGI->new }, qr/psgi_app/;
like dies { bridge('app.psgi') }, qr/psgi_app/;

subtest 'PSGI gets a complete, rewindable byte stream' => sub {
    my ($calls, $position, $first, $again) = (0);
    my $app = bridge(sub {
        my ($env) = @_;
        ++$calls;
        my $in = $env->{'psgi.input'};
        $position = $in->tell;
        $in->read($first, 64);
        $in->seek(0, 0) or die $!;
        $in->read($again, 64);
        return [200, ['Content-Type' => 'application/octet-stream'], [$first]];
    });
    isa_ok $app, ['PAGI::App'];
    my $last = Future->new;
    my @parts = (chunk("0\x00\x85", 1), $last);
    my @sent;
    my $call = $app->to_app->(http(), sub { shift @parts }, sub { push @sent, $_[0]; Future->done });
    ok !$call->is_ready;
    is [$calls, scalar @sent], [0, 0], 'no dispatch during the upload';
    $last->done({type => 'http.request', body => "\xA0\xC3\xA0\xC9"});
    $call->get;
    my $bytes = "0\x00\x85\xA0\xC3\xA0\xC9";
    is [$calls, $position, $first, $again], [1, 0, $bytes, $bytes];
};

subtest 'flat response fields and binary chunks' => sub {
    my $headers = ['Content-Type' => 'application/octet-stream', 'Set-Cookie' => 'a=1', 'Set-Cookie' => 'b=2'];
    my $res = client(sub { [200, $headers, ["0", "\x00\x85\xA0\xC3\xA0\xC9"]] })->get('/');
    is $res->content, "0\x00\x85\xA0\xC3\xA0\xC9";
    is $res->header_all('set-cookie'), ['a=1', 'b=2'];
    is $res->header('content-length'), undef;
    is $headers->[0], 'Content-Type', 'PSGI headers remain unchanged';
    my $empty = client(sub {
        my $in = $_[0]{'psgi.input'};
        is $in->tell, 0;
        is $in->read(my $buf, 1), 0;
        return [204, [], []];
    })->get('/');
    is [$empty->status, $empty->header('content-type'), $empty->content], [204, undef, ''];
};

subtest 'PSGI receives the length of a dechunked or unframed upload' => sub {
    for my $case (['1.1', ['Transfer-Encoding' => 'chunked']], ['2']) {
        my ($version, @fields) = @$case;
        my $scope = http(http_version => $version, headers => \@fields);
        my $original = [map { [@$_] } @fields];
        my @parts = (chunk('x=', 1), chunk('1'));
        my $app = bridge(sub {
            my ($env) = @_;
            ok !exists $env->{HTTP_TRANSFER_ENCODING}, 'the server already removed chunk framing';
            is $env->{CONTENT_LENGTH}, 3;
            my $in = $env->{'psgi.input'};
            is $in->tell, 0;
            $in->read(my $form, $env->{CONTENT_LENGTH} // 0);
            is $form, 'x=1', "HTTP/$version form";
            return [204, [], []];
        });
        $app->call($scope, sub { shift @parts }, sub { Future->done })->get;
        is $scope->{headers}, $original;
    }
};

subtest 'failed input never dispatches a partial body' => sub {
    my ($calls, $sends, $reads) = (0, 0, 0);
    my $app = bridge(sub { ++$calls; [204, [], []] })->to_app;
    my $send = sub { ++$sends; Future->done };
    my $other = $app->(http(type => 'sse'), sub { ++$reads; chunk('') }, $send);
    ok $other->is_failed;
    is $reads, 0;
    my @parts = (chunk('abc', 1), Future->fail("Client left\n", 'pagi.disconnected', 'client_closed'));
    my $lost = $app->(http(), sub { shift @parts }, $send);
    is [($lost->failure)[1,2]], ['pagi.disconnected', 'client_closed'];
    @parts = (chunk('abc', 1), Future->done({type => 'http.disconnect'}));
    like dies { $app->(http(), sub { shift @parts }, $send)->get }, qr/Incomplete HTTP body/;
    @parts = (chunk('abc', 1), chunk('de'));
    my $limited = PAGI::Middleware::BodyLimit->new(max_bytes => 4)->wrap($app);
    my $error = dies { $limited->(http(), sub { shift @parts }, $send)->get };
    isa_ok $error, ['PAGI::Exception::RequestBody'];
    is $error->status_code, 413;
    is [$calls, $sends], [0, 0];
};

subtest 'direct and callback responses deliver the same bytes and cookies' => sub {
    for my $body (["0", "\xFF"], []) {
        my $headers = ['Content-Type' => 'application/octet-stream',
            'Set-Cookie' => 'a=1', 'Set-Cookie' => 'b=2'];
        push @$headers, 'Content-Length' => '2' if @$body;
        my $status = @$body ? 201 : 200;
        for my $app (
            sub { [$status, $headers, $body] },
            sub { sub { $_[0]->([$status, $headers, $body]) } },
            sub { sub {
                my $writer = $_[0]->([$status, $headers]);
                $writer->write($_) for @$body;
                $writer->close;
            } },
        ) {
            my $res = client($app)->get('/');
            is [$res->status, $res->content, $res->header('content-length')],
                @$body ? [201, "0\xFF", '2'] : [200, '', undef];
            is $res->header_all('set-cookie'), ['a=1', 'b=2'];
        }
    }
};

subtest 'an unfinished response or exception never commits the headers' => sub {
    my @sent;
    my $run = sub {
        my ($app) = @_;
        return bridge($app)->call(http(), sub { chunk('') }, sub { push @sent, $_[0]; Future->done });
    };
    my $headers = ['Content-Type' => 'text/plain'];
    is dies { $run->(sub { sub {} })->get }, "PSGI application did not provide a response\n";
    is dies { $run->(sub { sub {
        my $writer = $_[0]->([200, $headers]);
        $writer->write('partial');
    } })->get }, "PSGI application did not close its writer\n";

    my $error = bless {}, 'Local::Failed';
    is dies { $run->(sub { die $error })->get }, exact_ref($error);
    is dies { $run->(sub { sub {
        my $writer = $_[0]->([200, $headers]);
        $writer->write('partial');
        $writer->close;
        die $error;
    } })->get }, exact_ref($error), 'even close waits for callback return';
    ok $run->(sub { [200, $headers, sub { 'pull' }] })->is_failed;
    is \@sent, [];
};

subtest 'a refused Host never reaches the legacy application' => sub {
    my $calls = 0;
    my $wrapped = PAGI::Middleware::TrustedHosts->new(hosts => ['shop.test'])->wrap(
        bridge(sub { ++$calls; [204, [], []] }));
    my $client = PAGI::Test::Client->new(app => $wrapped);
    is $client->get('/', headers => { Host => 'other.test' })->status, 400;
    is $calls, 0;
    is $client->get('/', headers => { Host => 'shop.test' })->status, 204;
    is $calls, 1;
};

done_testing;

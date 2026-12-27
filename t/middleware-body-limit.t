use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Middleware::BodyLimit;
use PAGI::Request;

my $http = { type => 'http' };
my $unexpected = sub { die 'unexpected channel call' };
sub body_event { return { type => 'http.request', body => $_[0], more => $_[1] // 0 } }
sub limited { return PAGI::Middleware::BodyLimit->new(max_bytes => $_[0])->wrap($_[1]) }

subtest 'declared overflow rejects before dispatch' => sub {
    my ($routes, $reads) = (0, 0);
    my $app = limited(4, sub { ++$routes; Future->done });
    for my $length ('5', '0005', '9' x 100) {
        my $error = dies { $app->({%$http, headers => [['Content-Length', $length]]},
            sub { ++$reads; Future->done }, $unexpected)->get };
        isa_ok $error, ['PAGI::Exception::RequestBody'];
        is [$error->status_code, $error->reason], [413, 'too_large'];
    }
    is [$routes, $reads], [0, 0];
};

subtest 'repeated lengths leave the receive limit in force without a snapshot' => sub {
    my ($routes, $reads) = (0, 0);
    my $app = limited(4, sub { ++$routes; return $_[1]->() });
    my $scope = {%$http, headers => [['Content-Length', '5'], ['content-length', '5']]};
    no warnings 'redefine', 'once';
    local *PAGI::HTTPConnection::new = sub { die 'built a connection' };
    local *PAGI::Headers::new = sub { die 'built a snapshot' };
    my $error = dies {
        $app->($scope, sub { ++$reads; Future->done(body_event('12345')) }, $unexpected)->get;
    };
    isa_ok $error, ['PAGI::Exception::RequestBody'] or return;
    is [$routes, $reads, $error->status_code], [1, 1, 413];
};

subtest 'configured limit stays consistent at dispatch and receive' => sub {
    my $middleware = PAGI::Middleware::BodyLimit->new(max_bytes => '0004');
    is $middleware->max_bytes, 4;
    $middleware->max_bytes('0004');
    my $app = $middleware->wrap(sub { Future->done });
    my $error = dies { $app->({%$http, headers => [['content-length', '5']]},
        $unexpected, $unexpected)->get };
    isa_ok $error, ['PAGI::Exception::RequestBody'];
};

subtest 'route catches a failed raw receive and sends its own response' => sub {
    my @events = (body_event('abc', 1), body_event('de'));
    my (@out, $accepted, $cleaned);
    my $app = limited(4, async sub {
        my ($scope, $receive, $send) = @_;
        $accepted = (await $receive->())->{body};
        my $ok = eval { await $receive->(); 1 };
        die 'expected overflow' if $ok;
        my $error = $@;
        die $error unless ref($error) && $error->reason eq 'too_large';
        $cleaned = 1;
        is dies { $receive->()->get }, exact_ref($error), 'overflow persists';
        await $send->({type => 'http.response.start', status => 413, headers => []});
        await $send->({type => 'http.response.body', body => 'route handled it'});
    });
    $app->($http, sub { Future->done(shift @events // die 'extra read') },
        sub { push @out, $_[0]; Future->done })->get;
    is [$accepted, $cleaned, $out[0]{status}, $out[1]{body}], ['abc', 1, 413, 'route handled it'];
};

subtest 'boundaries, passthrough and separate requests' => sub {
    for my $bad (undef, -1, '4.5', 'four') {
        like dies { PAGI::Middleware::BodyLimit->new(max_bytes => $bad) }, qr/max_bytes/;
    }
    for my $case ([0, ''], [4, 'abcd']) {
        my ($limit, $data) = @$case;
        my @events = (body_event('', 1), body_event($data));
        my @pending = @events;
        my $route = limited($limit, async sub {
            my (undef, $receive) = @_;
            for my $expected (@events) {
                is await $receive->(), exact_ref($expected);
            }
        });
        $route->({%$http, headers => [['content-length', "000$limit"]]},
            sub { Future->done(shift @pending) }, $unexpected)->get;
    }
    my $idle = limited(0, sub { Future->done });
    ok $idle->($http, $unexpected, $unexpected)->is_done;
    my $pass = limited(0, sub { is $_[1], exact_ref($unexpected); Future->done });
    $pass->({type => 'websocket'}, $unexpected, $unexpected)->get;

    my $read = limited(2, async sub { my $recv = $_[1]; await $recv->(); await $recv->() });
    my @last = (Future->new, Future->new);
    my @work = map {
        my @reads = (Future->done(body_event('a', 1)), $_);
        $read->($http, sub { shift @reads }, $unexpected);
    } @last;
    $_->done(body_event('b')) for @last;
    ok $_->is_done for @work;

    my $pull = limited(0, async sub { my $event = await $_[1]->(); return $event });
    # Observe forwarding inside the route; PAGI apps need not return a value.
    my $disconnect = {type => 'http.disconnect'};
    limited(0, async sub { is await $_[1]->(), exact_ref($disconnect) })
        ->($http, sub { Future->done($disconnect) }, $unexpected)->get;
    like dies { $pull->($http, sub { Future->fail('receive broke') }, $unexpected)->get }, qr/receive broke/;
    my $wait = Future->new;
    $pull->($http, sub { $wait }, $unexpected)->cancel;
    ok $wait->is_cancelled;
};
subtest 'Request readers share the middleware policy' => sub {
    my $multipart = "--x\r\nContent-Disposition: form-data; name=a\r\n\r\n1\r\n--x--\r\n";
    for my $case (['json', 'application/json', '123'],
                  ['form_params', 'application/x-www-form-urlencoded', 'x=1'],
                  ['uploads', 'multipart/form-data; boundary=x', $multipart]) {
        my ($method, $type, $wire) = @$case;
        my $route = limited(length($wire) - 1, async sub {
            my ($scope, $receive) = @_;
            my $req = PAGI::Request->new(scope => $scope, receive => $receive);
            await $req->$method;
        });
        my @chunks = (body_event(substr($wire, 0, -1), 1), body_event(substr($wire, -1)));
        my $error = dies { $route->({%$http, headers => [
            ['content-type', $type], ['content-length', '1']]},
            sub { Future->done(shift @chunks // die 'extra pull') }, $unexpected)->get };
        isa_ok $error, ['PAGI::Exception::RequestBody'];
        is $error->reason, 'too_large', $method;
    }
};

subtest 'a buffered failure releases storage and reaches all waiting readers' => sub {
    use lib 't/lib';
    require PAGITest::TempfileRequest;
    require File::Temp;
    my $dir = File::Temp->newdir;
    my ($req, $handle, $json);
    my $app = limited(3, sub {
        my ($scope, $receive) = @_;
        $req = PAGITest::TempfileRequest->new(scope => $scope, receive => $receive);
        $req->{temp_options} = [DIR => "$dir"];
        $handle = $req->body_handle;
        $json = $req->json;
        return $req->body;
    });
    my $final = Future->new;
    my @events = (Future->done(body_event('123', 1)), $final);
    my $work = $app->($http, sub { shift @events // die 'extra pull' }, $unexpected);
    is scalar(() = glob("$dir/*")), 1;
    $final->done(body_event('4'));
    my $error = dies { $work->get };
    is $error->reason, 'too_large';
    is dies { $_->get }, exact_ref($error) for ($json, $handle, $req->body, $req->text);
    is [glob("$dir/*")], [], 'request still lives, partial tempfile is gone';
};

subtest 'body limit example counts bytes and gives both overflows the same plain answer' => sub {
    skip_all 'example uses Perl 5.40' if $] < 5.040;
    require File::Temp;
    require JSON::PP;
    require PAGI::Test::ConnectionState;
    my $dir = File::Temp->newdir;
    local $ENV{PAGI_UPLOAD_DIR} = "$dir";
    my $app = do './examples/middleware/body-limit.pl' or die $@ || $!;
    my $post = sub {
        my ($headers, @events) = @_;
        my $scope = {type => 'http', method => 'POST', headers => $headers,
            'pagi.connection' => PAGI::Test::ConnectionState->new};
        my $receive = @events ? sub { Future->done(shift @events // die 'extra read') } : $unexpected;
        my @out;
        $app->($scope, $receive, sub { push @out, $_[0]; Future->done })->get;
        return ($out[0]{status}, $out[1]{body});
    };

    for my $body ("hello\n", 'x' x 65_536) {
        my ($status, $json) = $post->([['content-length', length $body]], body_event($body));
        is [$status, JSON::PP::decode_json($json)], [200, {bytes => length $body}];
    }
    my @declared = $post->([['content-length', 65_537]]);
    my @streamed = $post->([], body_event('x' x 65_536, 1), body_event('x'));
    is \@declared, [413, 'Request body exceeds 65536 bytes.'];
    is \@streamed, \@declared, 'same default response for both paths';
    is [glob("$dir/*")], [], 'the byte counter saves no files';
};

subtest 'upload example publishes only a complete body' => sub {
    skip_all 'example uses Perl 5.40' if $] < 5.040;
    require File::Temp;
    require JSON::PP;
    require PAGI::Test::ConnectionState;
    require PAGI::Middleware::ErrorHandler;
    my $dir = File::Temp->newdir;
    local $ENV{PAGI_UPLOAD_DIR} = "$dir";
    my $app = do './examples/request/limited-upload.pl' or die $@ || $!;
    my $scope = {type => 'http', method => 'POST', headers => [],
        'pagi.connection' => PAGI::Test::ConnectionState->new};
    my @out;
    my $send = sub {
        my ($event) = @_;
        is [glob("$dir/*")], [], 'cleanup precedes the 413' if ($event->{status} // 0) == 413;
        push @out, $event;
        return Future->done;
    };
    my $final = Future->new;
    my @events = (Future->done(body_event('abcd', 1)), $final);
    my $running = $app->($scope, sub { shift @events // die 'extra read' }, $send);
    is scalar(() = glob("$dir/*")), 1, 'route has staged an upload';
    is \@out, [], 'no success response yet';
    $final->done(body_event('x' x 65_536));
    $running->get;
    is [glob("$dir/*")], [], 'partial upload removed';
    is $out[0]{status}, 413;
    is JSON::PP::decode_json($out[1]{body}), {error => 'upload_too_large'};

    @out = ();
    $app->({%$scope, headers => [['content-length', 65_537]]}, $unexpected, $send)->get;
    is $out[0]{status}, 413;
    is JSON::PP::decode_json($out[1]{body}), {error => 'upload_too_large'};
    is [glob("$dir/*")], [];

    @out = ();
    $app->({%$scope, method => 'GET'}, $unexpected, $send)->get;
    my ($allow) = grep { lc($_->[0]) eq 'allow' } @{$out[0]{headers}};
    is [$out[0]{status}, $allow->[1]], [405, 'POST'], 'declined errors keep their headers';

    @out = ();
    my $data = "ok\0\xff";
    $app->($scope, sub { Future->done(body_event($data)) }, $send)->get;
    is $out[0]{status}, 201;
    my $id = JSON::PP::decode_json($out[1]{body})->{id};
    is [glob("$dir/*")], ["$dir/$id"];
    open my $saved, '<:raw', "$dir/$id" or die $!;
    local $/;
    is scalar(readline $saved), $data;

    @out = ();
    my $conn = PAGI::Test::ConnectionState->new;
    my $late = limited(0, async sub {
        my (undef, $receive, $send) = @_;
        await $send->({type => 'http.response.start', status => 200, headers => []});
        await $receive->();
    });
    my $error = dies { PAGI::Middleware::ErrorHandler->new->wrap($late)->(
        {%$scope, 'pagi.connection' => $conn}, sub { Future->done(body_event('x')) },
        sub { $conn->_mark_response_started; $send->(@_) })->get };
    is $error->reason, 'too_large';
    is scalar(@out), 1, 'no replacement response after start';
};
done_testing;

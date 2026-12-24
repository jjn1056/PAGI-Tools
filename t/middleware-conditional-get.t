use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Middleware::ConditionalGet;
use PAGI::Middleware::CORS;
use PAGI::Middleware::GZip;
use PAGI::Middleware::SecurityHeaders;
use PAGI::Response::Text;
use PAGI::Test::Client;
use PAGI::Utils qw(with_middleware);

my $date = 'Sun, 06 Nov 1994 08:49:37 GMT';
my $tag = 'W/"one,two"';
my $page = PAGI::Response::Text->new(
    content => "Today's report\n",
    headers => [etag => $tag, 'last-modified' => $date, 'cache-control' => 'no-cache'],
);
my $client = PAGI::Test::Client->new(
    app => PAGI::Middleware::ConditionalGet->new->wrap($page), lowercase_headers => 1,
);

subtest 'validate one shared page on each GET or HEAD' => sub {
    my $first = $client->get('/');
    is $first->status, 200;
    my $tags = [['If-None-Match' => '"old"'], ['if-none-match' => ' "one,two", "other"']];
    for my $method (qw(get head)) {
        my $res = $client->$method('/', headers => $tags);
        is $res->status, 304, $method;
        is $res->content, '';
        is $res->header('etag'), $tag;
        is $res->header('cache-control'), 'no-cache';
        is $res->header('last-modified'), $date;
        is $res->header('content-length'), undef;
        is $res->header('content-type'), undef;
    }
    for my $miss ('"One,two"', '"one,two", broken', '*, "one,two"', '', 'w/"one,two"') {
        my $res = $client->get('/', headers => {'if-none-match' => $miss, 'if-modified-since' => $date});
        is [$res->status, $res->content], [200, $first->content], "no date fallback for '$miss'";
    }
    is $client->get('/')->content, $first->content, 'the original response is reusable';
};

subtest 'a single valid date applies when the tag condition is absent' => sub {
    for my $value ($date, 'Sunday, 06-Nov-94 08:49:37 GMT', 'Sun Nov  6 08:49:37 1994',
                   'Sun, 06 Nov 1994 08:49:38 GMT') {
        is $client->get('/', headers => {'if-modified-since' => $value})->status, 304, $value;
    }
    for my $value ('Sun, 06 Nov 1994 08:49:36 GMT', 'tomorrow', '2026-01-01',
                   'Sun, 06 Foo 2026 08:49:37 GMT', 'Sun, 06 Nov 2026 08:49:37 GMT, bad') {
        is $client->get('/', headers => {'if-modified-since' => $value})->status, 200, $value;
    }
    is $client->get('/', headers => [map { ['if-modified-since', $date] } 1..2])
        ->status, 200, 'ignore repeated dates';
};

my $scope = {type => 'http', method => 'GET', headers => [['if-none-match', '*']]};
my $body = {type => 'http.response.body', body => 'bytes', more => 0};

subtest 'only GET and HEAD representations qualify' => sub {
    my $send = sub { die 'unexpected send' };
    my $pass = PAGI::Middleware::ConditionalGet->new->wrap(sub {
        is $_[2], exact_ref($send), 'no send wrapper';
        return Future->done;
    });
    $pass->({type => $_}, undef, $send)->get for qw(sse websocket lifespan);
    $pass->({%$scope, method => $_}, undef, $send)->get for qw(get POST);
    $pass->({%$scope, headers => []}, undef, $send)->get;

    for my $case ([200, [], '*', 304], [206, [], '*', 304],
            [200, [['etag', '"a"'], ['etag', '"a"']], '"a"', 200],
            [200, [['etag', 'w/"a"']], '"a"', 200],
            (map { [$_, [], '*', $_] } 204, 205, 301, 404, 500)) {
        my ($status, $headers, $condition, $want) = @$case;
        my $start = {type => 'http.response.start', status => $status, headers => $headers};
        my $app = PAGI::Middleware::ConditionalGet->new->wrap(sub { $_[2]->($start) });
        my @sent;
        $app->({%$scope, headers => [['if-none-match', $condition]]}, undef,
            sub { push @sent, $_[0]; Future->done })->get;
        is $sent[0]{status}, $want, "$status, $condition";
        is $sent[0], exact_ref($start) if $want == $status;
    }
};

subtest 'a replacement uses only the cache fields and finishes once without trailers' => sub {
    my @keep = (['etag', $tag], ['date', $date], ['vary', 'Accept'], ['expires', $date],
                ['cache-control', 'private'], ['content-location', '/a'], ['vary', 'Origin']);
    my $start = {type => 'http.response.start', status => 200, trailers => 1,
        headers => [@keep, ['trailer', 'x-count'], ['content-encoding', 'gzip']]};
    my $app = PAGI::Middleware::ConditionalGet->new->wrap(async sub {
        my $send = $_[2];
        await $send->($start);
        await $send->({%$body, more => 1});
        await $send->($body);
        await $send->({type => 'http.response.trailers', headers => [['x-count', 2]]});
    });
    my @sent;
    $app->($scope, undef, sub { push @sent, $_[0]; Future->done })->get;
    is \@sent, [{type => 'http.response.start', status => 304, headers => \@keep},
                {%$body, body => ''}];
    is $start->{status}, 200;
    is $start->{trailers}, 1;
    my $strict = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    is $strict->get('/', headers => $scope->{headers})->status, 304;
};

subtest 'queued chunks wait for their own replacement, never another request' => sub {
    my $app = PAGI::Middleware::ConditionalGet->new->wrap(sub {
        my $send = $_[2];
        my $start = $send->({type => 'http.response.start', status => 200, headers => []});
        my $chunk = $send->($body);
        return Future->needs_all($start, $chunk);
    });
    my $gate = Future->new;
    my @sent;
    my $work = $app->($scope, undef, sub {
        push @sent, $_[0];
        return @sent == 1 ? $gate : Future->done;
    });
    is scalar @sent, 1, 'the original chunk did not overtake the pending start';
    ok !$work->is_ready;
    my @other;
    $app->({%$scope, headers => [['if-none-match', '"old"']]}, undef,
        sub { push @other, $_[0]; Future->done })->get;
    is [$other[0]{status}, $other[1]{body}], [200, 'bytes'];
    $gate->done;
    $work->get;
    is [$sent[0]{status}, $sent[1]{body}], [304, ''];
};

subtest 'a failed replacement send stays failed' => sub {
    my $app = PAGI::Middleware::ConditionalGet->new->wrap(sub {
        $_[2]->({type => 'http.response.start', status => 200, headers => []});
    });
    for my $at (1, 2) {
        my $calls = 0;
        my $work = $app->($scope, undef, sub {
            ++$calls == $at ? Future->fail('gone', 'pagi.disconnected', 'lost') : Future->done;
        });
        is [$work->failure], ['gone', 'pagi.disconnected', 'lost'];
        is $calls, $at;
    }
};

subtest '304 varies on the same fields as a gzip 200, with CORS and security intact' => sub {
    my $origin = 'https://app.example.com';
    my $app = with_middleware($page,
        PAGI::Middleware::SecurityHeaders->new,
        PAGI::Middleware::CORS->new(origins => [$origin]),
        PAGI::Middleware::ConditionalGet->new,
        PAGI::Middleware::GZip->new(min_size => 1),
    );
    my $http = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my %request = (origin => $origin, 'accept-encoding' => 'gzip');
    my $full = $http->get('/', headers => \%request);
    is $full->header('content-encoding'), 'gzip';
    my $res = $http->get('/', headers => {%request, 'if-none-match' => $full->header('etag')});
    is $res->status, 304;
    is $res->header('content-encoding'), undef;
    is $res->header('vary'), 'Accept-Encoding, Origin';
    is $res->header('vary'), $full->header('vary');
    is $res->header('access-control-allow-origin'), $origin;
    is $res->header('x-content-type-options'), 'nosniff';
};

subtest 'example returns a tag the client can send back' => sub {
    skip_all 'the example needs Perl 5.40' if $] < 5.040;
    my $app = do './examples/middleware/conditional-get.pl' or die $@ || $!;
    my $http = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $response = $http->get('/');
    is $response->status, 200;
    is $http->get('/', headers => {'if-none-match' => $response->header('etag')})->status, 304;
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use PAGI::Headers;
use PAGI::Request;

my $date = 'Sun, 06 Nov 1994 08:49:37 GMT';
my $etag = '"menu-7"';
my $since = ['if-modified-since', $date];
my $match = ['if-none-match', '"old", W/"menu-7"'];
my $miss = ['if-none-match', '"menu-6"'];

sub request {
    my ($method, @headers) = @_;
    return PAGI::Request->new(
        scope => { type => 'http', method => $method, headers => \@headers },
        receive => sub { die 'unexpected body read' },
    );
}

subtest 'the same conditions apply in a handler and in middleware' => sub {
    for my $case (
        ['ordinary GET', [], 0],
        ['weak match in a list', [$match], 1],
        ['date alone', [$since], 1],
        ['stale tag takes precedence over the date', [$miss, $since], 0],
        ['broken list gets no date fallback', [['if-none-match', '"menu-7", broken'], $since], 0],
    ) {
        my ($label, $pairs, $expected) = @$case;
        my $headers = PAGI::Headers->new($pairs);
        my $req = request('GET', @$pairs);
        is !!$headers->not_modified(last_modified => $date, etag => $etag), !!$expected, "$label (headers)";
        is !!$req->not_modified(etag => $etag, last_modified => $date), !!$expected, "$label (request)";
    }
    ok request('HEAD', $match)->not_modified(etag => $etag), 'HEAD can reuse a tag';
    ok request('GET', $since)->not_modified(last_modified => $date), 'date without an ETag';
    ok !request('GET', $since)->not_modified(etag => $etag), 'no date to compare';
    ok request('GET', ['if-none-match', '*'])->not_modified, 'a current representation without a tag';
    ok !request('POST', $match)->not_modified(etag => $etag), 'POST cannot produce a 304';
};

subtest 'only a request that needs the menu runs the lookup' => sub {
    skip_all 'the example uses Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/request/conditional-get.pl' or die $@ || $!;
    my $http = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $first;
    my $trace = warnings { $first = $http->get('/') };
    is $trace, ["Loading menu 7\n"];
    is $first->status, 200;
    is $first->content, "Today's soup is tomato.\n";
    is $first->header('etag'), $etag;
    is $first->header('cache-control'), 'no-cache';

    for my $method (qw(get head)) {
        my $res;
        my $trace = warnings {
            $res = $http->$method('/', headers => {'If-None-Match' => $first->header('etag')});
        };
        is $trace, [], "$method skips the loader";
        is [$res->status, $res->content], [304, ''];
        is $res->header('etag'), $etag;
        is $res->header('cache-control'), 'no-cache';
        is $res->header('content-length'), undef;
    }

    my $fresh;
    $trace = warnings { $fresh = $http->get('/', headers => [$miss]) };
    is $trace, ["Loading menu 7\n"], 'an old tag needs the current menu';
    is [$fresh->status, $fresh->content], [200, $first->content];
};

done_testing;

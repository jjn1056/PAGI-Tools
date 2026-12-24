use v5.24;
use warnings;
use Test2::V0;
use Future ();
use PAGI::Exception::HTTP;
use PAGI::Headers;
use PAGI::Middleware::CORS;
use PAGI::Middleware::ErrorHandler;
use PAGI::Middleware::SecurityHeaders;
use PAGI::Response;
use PAGI::Test::Client;
use PAGI::Utils qw(with_middleware);

subtest 'defaults and explicit settings' => sub {
    my $page = PAGI::Response->new(content => 'hello');
    my $app = PAGI::Middleware::SecurityHeaders->new(app => $page);
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $res = $client->get('/');
    is $res->content, 'hello';
    is $res->header_all('x-frame-options'), ['SAMEORIGIN'];
    is $res->header_all('x-content-type-options'), ['nosniff'];
    is $res->header_all('x-xss-protection'), ['0'], 'the legacy filter is disabled by default';
    is $res->header_all('referrer-policy'), ['strict-origin-when-cross-origin'];
    is $res->header('strict-transport-security'), undef;
    is $res->header('content-security-policy'), undef;
    is $res->header('permissions-policy'), undef;

    my $custom = PAGI::Middleware::SecurityHeaders->new(
        x_frame_options => 'DENY', x_content_type_options => undef,
        referrer_policy => 'no-referrer', x_xss_protection => '1; mode=block',
        content_security_policy => "default-src 'self'", permissions_policy => 'camera=()',
    )->wrap($page);
    $res = PAGI::Test::Client->new(app => $custom, lowercase_headers => 1)->get('/');
    is $res->header('x-frame-options'), 'DENY';
    is $res->header('x-content-type-options'), undef;
    is $res->header('x-xss-protection'), '1; mode=block', 'an explicit setting overrides the default';
    is $res->header('referrer-policy'), 'no-referrer';
    is $res->header('content-security-policy'), "default-src 'self'";
    is $res->header('permissions-policy'), 'camera=()';
    my $disabled = PAGI::Middleware::SecurityHeaders->new(
        x_xss_protection => undef, x_frame_options => undef,
    )->wrap(PAGI::Response->new(headers => ['x-frame-options' => 'DENY']));
    $res = PAGI::Test::Client->new(app => $disabled)->get('/');
    is $res->header('x-xss-protection'), undef;
    is $res->header('x-frame-options'), 'DENY', 'undef leaves a route header alone';
    like dies { PAGI::Middleware::SecurityHeaders->new(frame_options => 'DENY') },
        qr/unknown option.*frame_options/;
};

subtest 'one start reused across HTTPS and HTTP, with route-specific fields' => sub {
    my $pairs = [
        ['X-Frame-Options' => 'DENY'], ['set-cookie' => 'a=1'],
        ['Content-Security-Policy' => "default-src 'none'"],
        ['content-security-policy' => "frame-ancestors 'none'"],
        ['set-cookie' => 'b=2'],
    ];
    my $start = {type => 'http.response.start', status => 200, headers => $pairs, trailers => 1};
    my $body = {type => 'http.response.body', body => 'part', more => 1};
    my $app = PAGI::Middleware::SecurityHeaders->new(
        content_security_policy => "default-src 'self'", strict_transport_security => 'max-age=300',
    )->wrap(sub {
        my (undef, undef, $send) = @_;
        $send->($start)->get;
        return $send->($body);
    });
    for my $scheme (qw(https http)) {
        my @out;
        my $scope = {type => 'http', scheme => $scheme, headers => [['x-forwarded-proto' => 'https']]};
        $app->($scope, undef, sub { push @out, $_[0]; Future->done })->get;
        my $fields = PAGI::Headers->new($out[0]{headers});
        is $fields->get_all('x-frame-options'), ['DENY'];
        is $fields->get_all('content-security-policy'), ["default-src 'none'", "frame-ancestors 'none'"];
        is $fields->get_all('set-cookie'), ['a=1', 'b=2'];
        is $fields->get_all('strict-transport-security'), $scheme eq 'https' ? ['max-age=300'] : [];
        is $out[0]{trailers}, 1;
        is $out[1], exact_ref($body);
    }
    is $start->{headers}, exact_ref($pairs);
    is scalar @$pairs, 5, 'no defaults leaked back to the original';
};

subtest 'stream starts, HTTP refusals and pass-through scopes' => sub {
    my $start = {type => 'sse.start', status => 200};
    my $pending = Future->new;
    my $middleware = PAGI::Middleware::SecurityHeaders->new(strict_transport_security => 'max-age=300');
    my $app = $middleware->wrap(sub { $_[2]->($start) });
    my $running = $app->({type => 'sse', scheme => 'https'}, undef, sub {
        my ($event) = @_;
        is $event->{type}, 'sse.start';
        my $fields = PAGI::Headers->new($event->{headers});
        is $fields->get_single('x-content-type-options'), 'nosniff';
        is $fields->get_single('strict-transport-security'), 'max-age=300';
        return $pending;
    });
    ok !exists $start->{headers};
    ok !$running->is_ready;
    $pending->fail("gone\n", 'pagi.disconnected');
    is [$running->failure], ["gone\n", 'pagi.disconnected'];

    my $refusal = $middleware->wrap(PAGI::Response->new(status => 403));
    my $client = PAGI::Test::Client->new(app => $refusal, lowercase_headers => 1);
    my $res = $client->sse('/');
    is $res->status, 403;
    is $res->header('x-frame-options'), 'SAMEORIGIN';
    my $send = sub { die 'unexpected send' };
    my $pass = $middleware->wrap(sub { is $_[2], exact_ref($send); Future->done });
    $pass->({type => $_}, undef, $send)->get for qw(websocket lifespan);
};

subtest 'outer security headers cover CORS preflights and rendered errors' => sub {
    my $origin = 'https://app.example.com';
    my $app = with_middleware(
        sub { die PAGI::Exception::HTTP->new(status_code => 403) },
        PAGI::Middleware::SecurityHeaders->new,
        PAGI::Middleware::CORS->new(origins => [$origin]),
        PAGI::Middleware::ErrorHandler->new,
    );
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $preflight = $client->options('/', headers => [
        [origin => $origin], ['access-control-request-method' => 'POST'],
    ]);
    my $error = $client->post('/', headers => [[origin => $origin]]);
    is $preflight->status, 204;
    is $error->status, 403;
    for my $res ($preflight, $error) {
        is $res->header_all('x-content-type-options'), ['nosniff'];
        is $res->header_all('access-control-allow-origin'), [$origin];
        is $res->header_all('vary'), ['Origin'];
    }
};

subtest 'the example lets a page choose its own frame policy' => sub {
    skip_all 'the example needs Perl 5.40' if $] < 5.040;
    my $app = do './examples/middleware/security-headers.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $home = $client->get('/');
    is $home->header_all('x-frame-options'), ['DENY'];
    is $home->header('content-security-policy'), "default-src 'self'";
    is $home->header('x-xss-protection'), '0';
    is $client->get('/widget')->header_all('x-frame-options'), ['SAMEORIGIN'];
    is $client->get('/')->header_all('x-frame-options'), ['DENY'];
};

done_testing;

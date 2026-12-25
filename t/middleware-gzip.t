use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use PAGI::Headers;
use PAGI::Middleware::CORS;
use PAGI::Middleware::ErrorHandler;
use PAGI::Middleware::GZip;
use PAGI::Response;
use PAGI::Response::JSON;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use PAGI::Utils qw(with_middleware);

my $text = "a row of bytes \xc3\xa9\n" x 100;
my $accept = ['accept-encoding' => 'gzip'];
my $type = ['content-type' => 'text/plain; charset=utf-8'];
my $page = PAGI::Response->new(content => $text, headers => [$type]);

sub unpack_gzip {
    my ($bytes) = @_;
    gunzip \$bytes => \my $plain or die $GunzipError;
    return $plain;
}

subtest 'negotiate across all fields and vary both representations' => sub {
    my $app = PAGI::Middleware::GZip->new(app => $page);
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    for my $case (
        [1, 'gzip'], [1, 'br', 'GZip; q=0.5'], [1, '*'], [1, '*;q=0, gzip'],
        [1, 'gzip;q=0.1'], [1, 'gzip;q=0.5, identity;q=0.5'],
        [0, 'gzip', 'gzip;q=0'], [0, 'gzip;q=0, identity;q=0'], [0, '*;q=0'],
        [0, 'gzip;q=oops'], [0, 'gzip;q=1.1'],
        [0], [0, ''], [0, 'identity'], [0, 'br'], [0, 'not-gzip'],
        [0, 'gzip;q=0'], [0, '*', 'gzip;Q=0.000'], [0, 'gzip;q=0.3, identity;q=0.8'],
    ) {
        my ($encode, @values) = @$case;
        my $res = $client->get('/', headers => [map { ['Accept-Encoding', $_] } @values]);
        is $res->header('content-encoding'), $encode ? 'gzip' : undef, join(' / ', @values) || 'none';
        is $res->header_all('vary'), ['Accept-Encoding'];
        is $res->content_length, length $res->content;
        is $encode ? unpack_gzip($res->content) : $res->content, $text;
    }
    is $page->headers, [$type, ['content-length', length $text]], 'response stays reusable';
    my $plain = $client->get('/', headers => [$accept, ['cache-control' => 'no-transform']]);
    is $plain->header('content-encoding'), undef;
    is $plain->content, $text;
};

subtest 'the threshold applies to one complete body event' => sub {
    for my $case (['', 0, 0], ['abcd', 5, 0], ['abcd', 4, 1]) {
        my ($body, $limit, $encode) = @$case;
        my $app = PAGI::Middleware::GZip->new(min_size => $limit, mime_types => ['text/*'])
            ->wrap(PAGI::Response->new(content => $body, content_type => 'Text/CSV', status => 404));
        my $res = PAGI::Test::Client->new(app => $app)->get('/', headers => [$accept]);
        is $res->status, 404;
        is $res->header('content-encoding'), $encode ? 'gzip' : undef;
        is $encode ? unpack_gzip($res->content) : $res->content, $body;
    }
    like dies { PAGI::Middleware::GZip->new(minsize => 1) }, qr/unknown option.*minsize/;
};

subtest 'CORS and gzip share Vary in either order' => sub {
    my $origin = 'https://app.example.com';
    for my $reverse (0, 1) {
        my @stack = (PAGI::Middleware::CORS->new(origins => [$origin]), PAGI::Middleware::GZip->new);
        @stack = reverse @stack if $reverse;
        my $response = PAGI::Response->new(content => $text, headers => [
            $type, ['vary' => 'Accept, ORIGIN'], ['vary' => 'accept'], ['set-cookie' => 'a=1'],
            ['set-cookie' => 'b=2'],
        ]);
        my $app = with_middleware($response, @stack);
        my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
        for my $req ([$accept], []) {
            my $res = $client->get('/', headers => [[origin => $origin], @$req]);
            is $res->header('access-control-allow-origin'), $origin;
            is $res->header_all('vary'), ['Accept, ORIGIN, Accept-Encoding'];
            is $res->header_all('set-cookie'), ['a=1', 'b=2'];
            is @$req ? unpack_gzip($res->content) : $res->content, $text;
        }
    }
};

my $scope = {type => 'http', method => 'GET', headers => [$accept],
             'pagi.connection' => PAGI::Test::ConnectionState->new};
my $start = {type => 'http.response.start', status => 200, headers => [$type], extra => 'kept'};
my $body = {type => 'http.response.body', body => $text};

sub drive {
    my (@events) = @_;
    my $app = PAGI::Middleware::GZip->new->wrap(async sub {
        my (undef, undef, $send) = @_;
        for my $event (@events) {
            await $send->($event);
        }
    });
    my @out;
    $app->($scope, undef, sub { push @out, $_[0]; Future->done })->get;
    return @out;
}

subtest 'preserve promises in the original response' => sub {
    for my $head (
        { %$start, status => 206 },
        { %$start, status => 304 },
        { %$start, headers => [['content-type' => 'image/png']] },
        (map { +{ %$start, headers => [$type, $_] } }
            ['Content-Range' => 'bytes 1-2/20'], ['content-encoding' => 'br'],
            ['cache-control' => 'public, No-Transform'], ['etag' => '"strong"'],
            ['Content-Digest' => 'sha-256=:value:']),
    ) {
        is [drive($head, $body)], [$head, $body], 'unmodified';
    }
    my ($weak) = drive({%$start, headers => [$type, ['etag', 'W/"same"'], ['vary', '*']]}, $body);
    my $fields = PAGI::Headers->new($weak->{headers});
    is $fields->get_single('etag'), 'W/"same"';
    is $fields->get_single('content-encoding'), 'gzip';
    is $fields->get_all('vary'), ['*'];
    my $trailers = {type => 'http.response.trailers', headers => [['digest', 'value']]};
    my $declared = {%$start, trailers => 1};
    is [drive($declared, $body, $trailers)], [$declared, $body, $trailers];
    open my $fh, '<', \$text or die $!;
    for my $payload ([file => '/example'], [fh => $fh]) {
        my $opaque = {type => 'http.response.body', @$payload};
        my ($head, $sent) = drive($start, $opaque);
        is $sent, exact_ref($opaque);
        is(PAGI::Headers->new($head->{headers})->get_all('content-encoding'), []);
    }
    my $flush = {type => 'http.fullflush'};
    my @sent = drive($start, $flush, $body);
    is [map { $_->{type} } @sent], [qw(http.response.start http.fullflush http.response.body)];
    is $sent[2], exact_ref($body), 'an early flush commits to the uncompressed response';
};

subtest 'each stream starts promptly and has its own encoder' => sub {
    my $head = {%$start, headers => [$type, ['content-length', 6]]};
    my $app = PAGI::Middleware::GZip->new->wrap(async sub {
        my ($request, $gate, $send) = @_;
        await $send->($head);
        await $send->({type => 'http.response.body', more => 1, body => $request->{path}, tag => 7});
        await $gate->();
        await $send->({type => 'http.response.body', body => 'done'});
    });
    my @streams;
    for my $path ('/a', '/b') {
        my (@sent, $gate);
        $gate = Future->new;
        my $running = $app->({%$scope, path => $path}, sub { $gate },
            sub { push @sent, $_[0]; Future->done });
        ok !$running->is_ready;
        is scalar @sent, 2, 'first chunk sent before the app resumes';
        my $headers = PAGI::Headers->new($sent[0]{headers});
        is $headers->get_single('content-encoding'), 'gzip';
        is $headers->get_all('content-length'), [];
        is $sent[0]{extra}, 'kept';
        is $sent[1]{tag}, 7;
        is $sent[1]{more}, 1;
        like $sent[1]{body}, qr/^\x1f\x8b/;
        push @streams, [$gate, $running, \@sent, $path];
    }
    for my $stream (reverse @streams) {
        my ($gate, $running, $sent, $path) = @$stream;
        $gate->done;
        $running->get;
        ok !exists $sent->[2]{more}, 'omitted more stays omitted';
        is unpack_gzip($sent->[1]{body}.$sent->[2]{body}), $path.'done';
    }
    is $head->{headers}, [$type, ['content-length', 6]];
};

subtest 'a second write cannot overtake a pending start and first write' => sub {
    my $app = PAGI::Middleware::GZip->new->wrap(async sub {
        my (undef, undef, $send) = @_;
        await $send->($start);
        my $one = $send->({type => 'http.response.body', body => 'one', more => 1});
        my $two = $send->({type => 'http.response.body', body => 'two'});
        await Future->wait_all($one, $two);
        $one->get;
        $two->get;
    });
    my $gate = Future->new;
    my @sent;
    my $work = $app->($scope, undef, sub {
        push @sent, $_[0];
        return @sent == 1 ? $gate : Future->done;
    });
    is scalar @sent, 1, 'neither body sent yet';
    $gate->done;
    $work->get;
    is [map { $_->{more} // 0 } @sent], [0, 1, 0];
    is unpack_gzip($sent[1]{body}.$sent[2]{body}), 'onetwo';
};

subtest 'a held start is sent once, no end is invented' => sub {
    my @only = drive($start);
    is [map { $_->{type} } @only], ['http.response.start'];
    is(PAGI::Headers->new($only[0]{headers})->get_all('content-encoding'), []);
    my @partial = drive($start, {%$body, more => 1});
    is scalar @partial, 2;
    is $partial[1]{more}, 1;
    my $failed = PAGI::Middleware::GZip->new->wrap(async sub {
        my (undef, undef, $send) = @_;
        await $send->($start);
        die "source failed\n";
    });
    my @seen;
    like dies { $failed->($scope, undef, sub { push @seen, $_[0]{type}; Future->done })->get },
        qr/source failed/;
    is \@seen, ['http.response.start'], 'an app failure does not swallow the start';
    my $app = PAGI::Middleware::GZip->new->wrap($page);
    for my $fail_at (1, 2) {
        my $pending = Future->new;
        my @sent;
        my $work = $app->($scope, undef, sub {
            push @sent, $_[0];
            return @sent == $fail_at ? $pending : Future->done;
        });
        ok !$work->is_ready;
        is scalar @sent, $fail_at;
        $pending->fail("gone\n", 'pagi.disconnected', 'client_closed');
        is [$work->failure], ["gone\n", 'pagi.disconnected', 'client_closed'];
        is scalar @sent, $fail_at, 'no retry or trailing send';
    }
    my $send = sub { die 'unexpected send' };
    my $pass = PAGI::Middleware::GZip->new->wrap(sub { is $_[2], exact_ref($send); Future->done });
    $pass->({type => $_}, undef, $send)->get for qw(sse websocket lifespan);
};

subtest 'an inner error handler can replace a start the server has not accepted' => sub {
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub {
        return PAGI::Response::JSON->new(status => 500,
            content_type => 'application/problem+json', content => {error => 'failed'});
    });
    for my $failure (qw(source send)) {
        my $app = async sub {
            my ($scope, undef, $send) = @_;
            await $send->($start);
            ok !$scope->{'pagi.connection'}->response_started, 'GZip still holds the 200';
            die "source failed\n" if $failure eq 'source';
            await $send->({%$body, more => 1});
        };
        my $stack = with_middleware($app, PAGI::Middleware::GZip->new, $handler);
        my @sent;
        my $client = PAGI::Test::Client->new(lowercase_headers => 1, app => sub {
            my ($scope, $receive, $send) = @_;
            return $stack->($scope, $receive, sub {
                my ($event) = @_;
                # An outer layer can reject the 200 after GZip has encoded the first chunk.
                return Future->fail("send failed\n")
                    if $failure eq 'send' && ($event->{status} // 0) == 200;
                push @sent, $event->{status} // $event->{type};
                return $send->($event);
            });
        });
        my $res;
        like warning { $res = $client->get('/', headers => [$accept]) },
            qr/exception after response completed/;
        is \@sent, [500, 'http.response.body'], 'only the replacement reaches the server';
        is $res->header('content-type'), 'application/problem+json';
        is $res->header('content-encoding'), undef;
        is $res->content, '{"error":"failed"}';
        is $res->exception, "$failure failed\n", 'the original failure survives';
    }
};

subtest 'the example serves the same report buffered and streamed' => sub {
    skip_all 'the example needs Perl 5.40' if $] < 5.040;
    my $app = do './examples/middleware/gzip.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $plain = $client->get('/', headers => [['accept-encoding', 'gzip;q=0']]);
    is $plain->header('content-encoding'), undef;
    like $plain->content, qr/Order 100 shipped/;
    for my $path ('/', '/stream') {
        my $res = $client->get($path, headers => [$accept]);
        is $res->header('content-encoding'), 'gzip';
        is $res->content_length, $path eq '/' ? length($res->content) : undef;
        is unpack_gzip($res->content), $plain->content;
    }
};

done_testing;

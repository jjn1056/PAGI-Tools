use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::App::URLMap;
use PAGI::Exception::HTTP;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::ErrorHandler;
use PAGI::Middleware::GZip;
use PAGI::Middleware::RequestId;
use PAGI::Middleware::ServerError;
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Response::Text;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use PAGI::Test::Response;
use PAGI::Utils qw(with_middleware);

sub scope {
    return {type => 'http', method => 'GET', path => '/', headers => [],
            'pagi.connection' => PAGI::Test::ConnectionState->new, @_};
}

sub recorder {
    my ($scope, $events, $body_sent) = @_;
    return sub {
        my ($event) = @_;
        push @$events, $event;
        if ($event->{type} eq 'http.response.start') {
            $scope->{'pagi.connection'}->_mark_response_started;
        } elsif ($body_sent && $event->{type} eq 'http.response.body') {
            return $body_sent;
        }
        return Future->done;
    };
}

subtest 'a synchronous die waits for the safe 500 before propagating' => sub {
    my $scope = scope();
    my $body_sent = Future->new;
    my @sent;
    my $app = PAGI::Middleware::ServerError->new->wrap(sub { die "private detail\n" });
    my $work = $app->($scope, undef, recorder($scope, \@sent, $body_sent));
    is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
    is [$sent[0]{status}, $sent[1]{body}], [500, 'Internal Server Error'];
    ok !$work->is_ready;
    $body_sent->done;
    is scalar($work->failure), "private detail\n";
};

subtest 'losing the 500 body preserves the original failure' => sub {
    my $error = bless {}, 'Local::Failure';
    my $scope = scope();
    my $body_sent = Future->new;
    my @sent;
    my $app = PAGI::Middleware::ServerError->new->wrap(sub { Future->fail($error) });
    my $work = $app->($scope, undef, recorder($scope, \@sent, $body_sent));
    ok !$work->is_ready;
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    $body_sent->fail("gone\n", 'pagi.disconnected', 'client_closed');
    is scalar($work->failure), exact_ref($error);
    is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
};

subtest 'a failed send keeps its category and details for both 4xx and 5xx' => sub {
    for my $status (404, 503) {
        my $scope = scope();
        my $body_sent = Future->new;
        my @sent;
        my $error = PAGI::Exception::HTTP->new(status_code => $status);
        my $app = PAGI::Middleware::ServerError->new->wrap(sub { die $error });
        my $work = $app->($scope, undef, recorder($scope, \@sent, $body_sent));
        is $sent[0]{status}, $status;
        ok !$work->is_ready;
        $body_sent->fail("write failed\n", 'output', 'disk full');
        is [$work->failure], ["write failed\n", 'output', 'disk full'];
    }
};

subtest 'a renderer or an HTTP exception takes precedence over fallback' => sub {
    my $calls = 0;
    my $handler = PAGI::Middleware::ServerError->new(
        renderer => sub {
            return unless ref($_[0]) eq 'Local::Gone';
            return PAGI::Response::Text->new(status => 410, content => 'deleted');
        },
        fallback => sub { ++$calls; return },
    );
    my $error = bless {}, 'Local::Gone';
    my $client = PAGI::Test::Client->new(app => $handler->wrap(sub { die $error }));
    my $gone = $client->get('/');
    is [$gone->status, $gone->content, $gone->exception], [410, 'deleted', undef];

    $error = PAGI::Exception::HTTP->new(status_code => 401, headers => ['www-authenticate', 'Bearer']);
    my $auth = $client->get('/');
    is [$auth->status, $auth->header('www-authenticate'), $auth->exception], [401, 'Bearer', undef];

    $error = PAGI::Exception::HTTP->new(status_code => 503, headers => ['retry-after', '20']);
    my $busy;
    like warning { $busy = $client->get('/') }, qr/exception after response completed: 503/;
    is [$busy->status, $busy->header('retry-after'), $busy->exception], [503, '20', exact_ref($error)];
    is $calls, 0;
};

subtest 'fallback sees the original error and scope once after the renderer declines' => sub {
    my ($scope, $context, @calls);
    my $error = bless {}, 'Local::Failure';
    my $fallback = sub {
        $context = wantarray;
        push @calls, 'fallback';
        is [@_], [exact_ref($error), exact_ref($scope)];
        return PAGI::Response::JSON->new(status => 500, content => {
            error => 'internal_server_error', request_id => $_[1]{'pagi.request_id'},
        });
    };
    my $handler = PAGI::Middleware::ServerError->new(
        renderer => sub { push @calls, 'renderer'; return }, fallback => $fallback,
    );
    my $app = with_middleware(sub {
        $scope = $_[0];
        return Future->fail($error);
    }, PAGI::Middleware::RequestId->new, $handler);
    my $client = PAGI::Test::Client->new(app => $app);
    my $res;
    like warning { $res = $client->get('/') }, qr/exception after response completed/;
    is \@calls, [qw(renderer fallback)];
    is $context, '', 'scalar context';
    is $res->exception, exact_ref($error);
    is $res->status, 500;
    is $res->json->{error}, 'internal_server_error';
    ok length $res->header('x-request-id');
    is $res->json->{request_id}, $res->header('x-request-id');
    is $handler->fallback, exact_ref($fallback);
};

subtest 'a mistaken 4xx fallback cannot swallow a crash' => sub {
    my $scope = scope();
    for my $decline (sub { return }, sub { return undef }) {
        my $handler = PAGI::Middleware::ServerError->new(fallback => $decline);
        is $handler->response_for("bug\n", $scope)->status, 500;
    }
    for my $case ([499, 500], [500, 500], [599, 599], [600, 500]) {
        my ($status, $want) = @$case;
        my $custom = PAGI::Response::Text->new(status => $status, content => 'custom');
        my $handler = PAGI::Middleware::ServerError->new(fallback => sub { $custom });
        my $answer = $handler->response_for("bug\n", $scope);
        is $answer->status, $want, "fallback status $status";
        is $answer, exact_ref($custom) if $want == $status;
    }
    my $app = PAGI::Middleware::ServerError->new(
        fallback => sub { PAGI::Response::Text->new(status => 404, content => 'missing') },
    )->wrap(sub { die "bug\n" });
    my @sent;
    my $work = $app->($scope, undef, recorder($scope, \@sent));
    is [$sent[0]{status}, $sent[1]{body}], [500, 'Internal Server Error'];
    is scalar $work->failure, "bug\n";
};

subtest 'a callback failure propagates unchanged without retrying' => sub {
    for my $which (qw(renderer fallback)) {
        my @calls;
        my $app = PAGI::Middleware::ServerError->new(
            renderer => sub { push @calls, 'renderer'; die "template\n" if $which eq 'renderer'; return },
            fallback => sub { push @calls, 'fallback'; die "template\n" },
        )->wrap(sub { die "original\n" });
        my $work = $app->(scope(), undef, sub { die 'unexpected send' });
        is scalar($work->failure), "template\n";
        is \@calls, $which eq 'renderer' ? ['renderer'] : [qw(renderer fallback)];
    }
};

subtest 'an explicit 500 from the app passes through' => sub {
    my $app = PAGI::Middleware::ServerError->new(
        renderer => sub { die 'unexpected renderer' }, fallback => sub { die 'unexpected fallback' },
    )->wrap(PAGI::Response::Text->new(status => 500, content => 'maintenance'));
    my $res = PAGI::Test::Client->new(app => $app)->get('/');
    is [$res->status, $res->content, $res->exception], [500, 'maintenance', undef];
};

# A session loads before dispatch and saves just before forwarding a start.
sub with_session {
    my ($app, $save, $fail_load) = @_;
    return sub {
        my ($scope, $receive, $send) = @_;
        die "load failed\n" if $fail_load;
        return $app->($scope, $receive, sub {
            $save->() if $_[0]{type} eq 'http.response.start';
            return $send->($_[0]);
        });
    };
}

subtest 'the emergency response bypasses a failing session or template' => sub {
    for my $case (qw(handled load save template outside)) {
        my $saves = 0;
        my $save = sub {
            ++$saves;
            die "save failed\n" if $case eq 'save' || $case eq 'outside';
        };
        my $inner = PAGI::Middleware::ErrorHandler->new(renderer => sub {
            die "template failed\n" if $case eq 'template';
            return PAGI::Response::Text->new(status => 404, content => 'no page');
        })->wrap(sub { PAGI::Exception::HTTP->throw(status_code => 404) });
        my $outer = PAGI::Middleware::ServerError->new;
        my $app = $case eq 'outside'
            ? with_session($outer->wrap($inner), $save)
            : $outer->wrap(with_session($inner, $save, $case eq 'load'));
        my $scope = scope();
        my @sent;
        my $work = $app->($scope, undef, recorder($scope, \@sent));
        if ($case eq 'outside') {
            is [$saves, scalar @sent], [2, 0], 'both replies tried the broken save';
            is scalar($work->failure), "save failed\n";
            next;
        }
        is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)], $case;
        is $saves, $case eq 'handled' || $case eq 'save' ? 1 : 0, "$case saves";
        if ($case eq 'handled') {
            is [$sent[0]{status}, $sent[1]{body}], [404, 'no page'];
            ok $work->is_done;
        } else {
            is [$sent[0]{status}, $sent[1]{body}], [500, 'Internal Server Error'];
            is scalar($work->failure), "$case failed\n";
        }
    }
};

subtest 'the mounted API can own its 404s and choose who handles a crash' => sub {
    my $error = PAGI::Exception::HTTP->new(status_code => 404);
    my $child = sub { die $error };
    my $mount = sub {
        my ($api) = @_;
        my $site = PAGI::App::URLMap->new->mount('/api', $api)->to_app;
        return PAGI::Middleware::ServerError->new(renderer => sub {
            return unless ref($_[0]) eq 'PAGI::Exception::HTTP';
            return PAGI::Response::Text->new(status => 404, content => 'site 404');
        })->wrap($site);
    };
    my $site = PAGI::Test::Client->new(app => $mount->($child));
    is $site->get('/api')->content, 'site 404';
    my $renderer = sub {
        return unless ref($_[0]) eq 'PAGI::Exception::HTTP';
        return PAGI::Response::JSON->new(status => 404, content => {api => 404});
    };
    my $api = PAGI::Middleware::ErrorHandler->new(renderer => $renderer)->wrap($child);
    my $client = PAGI::Test::Client->new(app => $mount->($api));
    is $client->get('/api')->json, {api => 404};
    $error = bless {}, 'Local::Failure';
    my $res;
    like warning { $res = $client->get('/api') }, qr/exception after response completed/;
    is [$res->status, $res->content, $res->exception], [500, 'Internal Server Error', exact_ref($error)];

    my $local = PAGI::Middleware::ServerError->new(renderer => $renderer, fallback => sub {
        return PAGI::Response::JSON->new(status => 500, content => {api => 500});
    })->wrap($child);
    my $saves = 0;
    my $app = $mount->(with_session($local, sub { ++$saves }));
    my $scope = scope(path => '/api');
    my @sent;
    my $work = $app->($scope, undef, recorder($scope, \@sent));
    is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
    is [$saves, $sent[0]{status}, $sent[1]{body}], [1, 500, '{"api":500}'];
    is scalar $work->failure, exact_ref($error);
};

subtest '413 waits for the upload owner to discard partial work' => sub {
    my ($dispatches, $reads) = (0, 0);
    my $cleanup = Future->new;
    my @trace;
    my $upload = async sub {
        my ($scope, $receive) = @_;
        ++$dispatches;
        my $req = PAGI::Request->new(scope => $scope, receive => $receive);
        my $ok = eval { await $req->body; 1 };
        return if $ok;
        my $error = $@;
        await $cleanup;
        push @trace, 'cleaned';
        die $error;
    };
    my $app = with_middleware($upload, PAGI::Middleware::ServerError->new,
        PAGI::Middleware::BodyLimit->new(max_bytes => 3));
    my @bytes = ('abc', 'd');
    my $receive = sub {
        ++$reads;
        return Future->done({type => 'http.request', body => shift @bytes, more => @bytes ? 1 : 0});
    };
    my $early = scope(method => 'POST', headers => [['content-length', '4']]);
    my @early;
    $app->($early, $receive, recorder($early, \@early))->get;
    is [$dispatches, $reads], [0, 0];
    is $early[0]{status}, 413;
    my $scope = scope(method => 'POST');
    my @sent;
    my $send = recorder($scope, \@sent);
    my $work = $app->($scope, $receive, sub {
        push @trace, 'sent' . $_[0]{status} if $_[0]{type} eq 'http.response.start';
        return $send->(@_);
    });
    is [$dispatches, $reads], [1, 2];
    is \@sent, [];
    ok !$work->is_ready;
    $cleanup->done;
    $work->get;
    is \@trace, [qw(cleaned sent413)];
    is $sent[1]{body}, $early[1]{body};
};

subtest 'GZip releases a held start before the outer handler decides' => sub {
    for my $started (0, 1) {
        my $calls = 0;
        my $handler = PAGI::Middleware::ServerError->new(fallback => sub {
            ++$calls;
            return PAGI::Response::JSON->new(status => 500,
                content_type => 'application/problem+json', content => {error => 'failed'});
        });
        my $crash = async sub {
            my ($scope, undef, $send) = @_;
            if ($started) {
                await $send->({type => 'http.response.start', status => 200,
                    headers => [['content-type', 'text/plain']]});
                ok !$scope->{'pagi.connection'}->response_started, 'GZip still holds the start';
            }
            die "source failed\n";
        };
        my $scope = scope(headers => [['accept-encoding', 'gzip']]);
        my @sent;
        my $app = with_middleware($crash, $handler, PAGI::Middleware::GZip->new);
        my $work = $app->($scope, undef, recorder($scope, \@sent));
        is scalar $work->failure, "source failed\n";
        if ($started) {
            is [map { $_->{type} } @sent], ['http.response.start'];
            is [$calls, $sent[0]{status}], [0, 200];
        } else {
            is [map { $_->{type} } @sent], [qw(http.response.start http.response.body)];
            is [$calls, $sent[0]{status}, $sent[1]{body}], [1, 500, '{"error":"failed"}'];
        }
    }
};

subtest 'the upload example exposes the request ID on both 413 paths and the 500' => sub {
    plan skip_all => 'example uses Perl 5.40' if $] < 5.040;
    my $app = do './examples/middleware/server-error.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app, lowercase_headers => 1);
    my $limit = 'x' x 65_536;
    my $allowed = 'https://app.example.com';
    for my $origin ($allowed, 'https://other.example.com') {
        my $headers = [[origin => $origin]];
        my $ok = $client->post('/', headers => $headers, body => $limit);
        is $ok->status, 200;
        is $ok->json, {bytes => 65_536};
        my $early = $client->post('/', headers => [@$headers, ['content-length', '65537']],
            body => $limit . 'd');
        is $early->status, 413;
        my $scope = scope(method => 'POST', headers => $headers);
        my @chunks = ({type => 'http.request', body => $limit, more => 1},
                      {type => 'http.request', body => 'd', more => 0});
        my @sent;
        $app->($scope, sub { Future->done(shift @chunks) }, recorder($scope, \@sent))->get;
        my $late = PAGI::Test::Response->new(events => \@sent);
        is [$late->status, $late->content], [413, $early->content];
        my $crash;
        like warning { $crash = $client->get('/fail', headers => $headers) },
            qr/exception after response completed: deliberate failure/;
        is [$crash->status, $crash->content], [500, 'Internal Server Error'];
        for my $res ($early, $late, $crash) {
            like $res->header('x-request-id'), qr/\S+/;
            is scalar @{$res->header_all('x-request-id')}, 1;
            is $res->header('access-control-allow-origin'), $origin eq $allowed ? $origin : undef;
            is $res->header('access-control-expose-headers'), $origin eq $allowed ? 'X-Request-ID' : undef;
        }
    }
};

done_testing;

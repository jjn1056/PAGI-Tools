use v5.24;
use warnings;
use utf8;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use Scalar::Util ();
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use Test::Lib;
use PAGITest::BrokenException ();

use PAGI::Exception::HTTP;
use PAGI::Exception::RequestBody;
use PAGI::Middleware::ErrorHandler;
use PAGI::Response::JSON;
use PAGI::Response::Text;

# An app that throws what it's given, before responding.
sub throws {
    my ($error) = @_;
    return async sub { die $error };
}

sub http_error { PAGI::Exception::HTTP->new(@_) }

sub get {
    my ($app, $handler) = @_;
    $handler //= PAGI::Middleware::ErrorHandler->new;
    return PAGI::Test::Client->new(app => $handler->wrap($app))->get('/');
}

package Local::Gone {
    sub new { bless {}, shift }
}

package Local::Errors {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';

    sub response_for {
        my ($self, $error, $scope) = @_;
        return PAGI::Response::JSON->new(status => 410, content => { error => 'deleted' })
            if Scalar::Util::blessed($error) && $error->isa('Local::Gone');
        return $self->SUPER::response_for($error, $scope);
    }
}

package Local::BadAnswer {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';
    sub response_for { die "bad answer\n" }
}

package Local::NotAResponse {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';
    sub response_for { 'not a response' }
}

# Something that can be called, but isn't a Response: it has no status.
package Local::Callable {
    use Future::AsyncAwait;
    sub new { bless {}, shift }
    async sub call {
        my ($self, $scope, $receive, $send) = @_;
        await $send->({ type => 'http.response.start', status => 404, headers => [] });
        await $send->({ type => 'http.response.body', body => '', more => 0 });
    }
}

package Local::AnswersWithAnApp {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';
    sub response_for { Local::Callable->new }
}

# A layer that adds a header to every response start it sends on.
package Local::AddHeader {
    use parent -norequire, 'PAGI::Middleware';
    use Future::AsyncAwait;

    async sub call {
        my ($self, $scope, $receive, $send) = @_;
        my $adding = async sub {
            my ($event) = @_;
            $event = { %$event, headers => [@{ $event->{headers} }, ['x-layer', 'yes']] }
                if $event->{type} eq 'http.response.start';
            await $send->($event);
        };
        await $self->app->($scope, $receive, $adding);
    }
}

subtest 'a thrown HTTP error is answered as plain text, and ends there' => sub {
    my $res = get(throws(http_error(status_code => 404)));
    is $res->status, 404, 'its status';
    is $res->content, 'Not Found', 'no message: the reason phrase';
    is $res->header('content-type'), 'text/plain; charset=utf-8', 'plain text';
    is $res->exception, undef, 'handled: nothing goes on to the server';

    is get(throws(http_error(status_code => 404, client_message => 'No note 9.')))->content, 'No note 9.',
        'a message';
    $res = get(throws(http_error(status_code => 401, client_message => 'Sign in first.',
        headers => [['www-authenticate', 'Bearer'], ['retry-after', '30']])));
    is [$res->header('www-authenticate'), $res->header('retry-after')], ['Bearer', '30'], 'its headers are sent';
};

package Local::RateLimit {
    sub status_code    { 429 }
    sub client_message { 'Try again later.' }
    sub headers        { [['retry-after', '30']] }
}

package Local::RateLimitHandler {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';

    sub _is_http_exception {
        my ($self, $error) = @_;
        return 1 if Scalar::Util::blessed($error) && $error->isa('Local::RateLimit');
        return $self->SUPER::_is_http_exception($error);
    }
}

subtest 'a subclass can recognize another exception for the default plain text answer' => sub {
    my $error = bless {}, 'Local::RateLimit';
    is get(throws($error))->exception, exact_ref($error), 'the default handler lets it through';

    my $handler = Local::RateLimitHandler->new;
    my $res = get(throws($error), $handler);
    is [$res->status, $res->content, $res->header('retry-after'), $res->exception],
        [429, 'Try again later.', '30', undef];
    is get(throws(http_error(status_code => 404)), $handler)->content, 'Not Found',
        'the parent still recognizes PAGI HTTP exceptions';
};

subtest 'a renderer can answer an application exception' => sub {
    my $gone = Local::Gone->new;
    my ($inner_scope, $context, @seen);
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub {
        $context = wantarray;
        push @seen, [@_];
        return PAGI::Response::JSON->new(status => 410, content => {error => 'deleted'});
    });
    my $res = get(async sub { $inner_scope = $_[0]; die $gone }, $handler);
    is scalar(@seen), 1, 'one callback per error';
    ok defined($context) && !$context, 'scalar context';
    is $seen[0], [exact_ref($gone), exact_ref($inner_scope)], 'original error and scope';
    is [$res->status, $res->content, $res->exception], [410, '{"error":"deleted"}', undef];
};

subtest 'declining a response keeps the default HTTP answer or propagates the error' => sub {
    my $calls = 0;
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub {
        my ($error) = @_;
        ++$calls;
        return unless Scalar::Util::blessed($error) && $error->isa('PAGI::Exception::RequestBody');
        return undef unless $error->reason eq 'too_large';
        return PAGI::Response::JSON->new(status => 413, content => {error => 'upload_too_large'});
    });
    my $fields = get(throws(PAGI::Exception::RequestBody->new(
        status_code => 413, reason => 'too_many_fields', client_message => 'Too many fields.',
    )), $handler);
    is [$fields->status, $fields->content], [413, 'Too many fields.'];
    my $auth = get(throws(http_error(status_code => 401, headers => [['www-authenticate', 'Bearer']])), $handler);
    is $auth->header('www-authenticate'), 'Bearer';
    my $gone = Local::Gone->new;
    is get(throws($gone), $handler)->exception, exact_ref($gone);
    is $calls, 3;
};

package Local::Declines {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';
    sub response_for { return }
}

subtest 'a subclass decides when to delegate to the renderer' => sub {
    my $calls = 0;
    my $renderer = sub {
        ++$calls;
        return PAGI::Response::Text->new(status => 409, content => 'Conflict');
    };
    my $handler = Local::Errors->new(renderer => $renderer);
    my $gone = Local::Gone->new;
    is get(throws($gone), $handler)->status, 410, 'subclass answered';
    is get(throws(http_error(status_code => 404)), $handler)->status, 409, 'SUPER delegated';
    is get(throws($gone), Local::Declines->new(renderer => $renderer))->exception, exact_ref($gone);
    is $calls, 1;
};

subtest 'a renderer can answer a string error without hiding a 500' => sub {
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub {
        return PAGI::Response::Text->new(status => 500, content => 'Sorry.') if $_[0] eq "boom\n";
        return;
    });
    my $page;
    like(warning { $page = get(throws("boom\n"), $handler) }, qr/exception after response completed: boom/);
    is [$page->status, $page->content], [500, 'Sorry.'];
};

subtest 'a 5xx is answered, then goes on to the server' => sub {
    my $error = http_error(status_code => 503, client_message => 'Resting.', headers => [['retry-after', '30']],
        cause => 'database: connection refused');
    my $res;
    # The response is complete when the error goes on, so the client warns,
    # as a server logs it.
    like(warning { $res = get(throws($error)) },
        qr/\Aexception after response completed: 503 Resting\. \(cause: database: connection refused\)/,
        'the error goes on to the server, which logs it with its cause');
    is [$res->status, $res->content, $res->header('retry-after')], [503, 'Resting.', '30'],
        'the answer: the message shown for a 5xx too';
    my $raising = PAGI::Test::Client->new(app => PAGI::Middleware::ErrorHandler->new->wrap(throws($error)),
        raise_app_exceptions => 1);
    is dies { $raising->get('/') }, exact_ref($error), 'the same error, unchanged';
};

subtest 'a subclass answers its own exceptions' => sub {
    my $res = PAGI::Test::Client->new(app => Local::Errors->new->wrap(throws(Local::Gone->new)))->get('/');
    is [$res->status, $res->json], [410, { error => 'deleted' }], "the subclass's answer";
    is $res->exception, undef, 'handled';
    is(PAGI::Test::Client->new(app => Local::Errors->new->wrap(throws(http_error(status_code => 404))))->get('/')->status,
        404, 'and the parent still answers HTTP errors');
};

package Local::Page500 {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';
    sub response_for { PAGI::Response::Text->new(status => 500, content => 'Sorry.') }
}

subtest 'a 500 page of your own still lets the error go on' => sub {
    my $res;
    like(warning { $res = PAGI::Test::Client->new(app => Local::Page500->new->wrap(throws("boom\n")))->get('/') },
        qr/\Aexception after response completed: boom/, 'the error reaches the server');
    is [$res->status, $res->content], [500, 'Sorry.'], 'after the page is sent';
};

subtest 'anything else goes on to the server, unchanged' => sub {
    my $res = get(throws("boom\n"));
    is $res->status, 500, "the client's 500";
    is $res->exception, "boom\n", 'a string, byte for byte';

    my $gone = Local::Gone->new;
    is get(throws($gone))->exception, exact_ref($gone), 'an object no one answers, the same object';
};

subtest 'once the response started, it goes on to the server' => sub {
    my $error = http_error(status_code => 404);
    my $app = async sub {
        my ($scope, $receive, $send) = @_;
        await $send->({ type => 'http.response.start', status => 200, headers => [['content-type', 'text/plain']] });
        await $send->({ type => 'http.response.body', body => 'part', more => 1 });
        die $error;
    };
    my $attempts = 0;
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub { ++$attempts; return });
    my $res = PAGI::Test::Client->new(app => $handler->wrap($app))->stream('/')->response;
    is $attempts, 0, 'no renderer after response start';
    is [$res->status, $res->content], [200, 'part'], 'what was sent stands: no second start';
    is $res->exception, exact_ref($error), 'and the error goes on';
};

subtest 'a WebSocket before accept is refused with an HTTP response' => sub {
    my $client = PAGI::Test::Client->new(app => PAGI::Middleware::ErrorHandler->new->wrap(
        throws(http_error(status_code => 403, client_message => 'No.'))));
    my $ws = $client->websocket('/');
    ok $ws->refused, 'refused';
    is [$ws->response->status, $ws->response->content], [403, 'No.'], 'with the HTTP error';
};

subtest 'an SSE stream before start is refused the same way' => sub {
    my $client = PAGI::Test::Client->new(app => PAGI::Middleware::ErrorHandler->new->wrap(
        throws(http_error(status_code => 404))));
    my $res = $client->sse('/');
    is [$res->status, $res->content], [404, 'Not Found'], 'an HTTP 404';
};

subtest 'lifespan passes straight through' => sub {
    my $inner = async sub {
        my ($scope, $receive, $send) = @_;
        die "only lifespan here\n" unless $scope->{type} eq 'lifespan';
        while (1) {
            my $event = await $receive->();
            if ($event->{type} eq 'lifespan.startup') {
                $scope->{state}{ready} = 'yes';
                await $send->({ type => 'lifespan.startup.complete' });
            }
            elsif ($event->{type} eq 'lifespan.shutdown') {
                await $send->({ type => 'lifespan.shutdown.complete' });
                return;
            }
        }
    };
    my $client = PAGI::Test::Client->new(app => PAGI::Middleware::ErrorHandler->new->wrap($inner), lifespan => 1);
    $client->start;
    is $client->state->{ready}, 'yes', "the inner app's startup ran, and its state is there";
    $client->stop;

    my $declining = PAGI::Test::Client->new(app => PAGI::Middleware::ErrorHandler->new->wrap(throws("no lifespan here\n")),
        lifespan => 1);
    like dies { $declining->start }, qr/no lifespan here/, "a lifespan app's own error goes on as it is";
};

subtest 'a renderer or response_for failure reaches the caller unchanged' => sub {
    my $error = http_error(status_code => 404);
    my $failure = bless {}, 'Local::TemplateError';
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub { die $failure });
    my $res = get(throws($error), $handler);
    is $res->status, 500, "the client's 500";
    is $res->exception, exact_ref($failure), 'the renderer exception itself';

    $res = get(throws($error), Local::BadAnswer->new);
    is $res->exception, "bad answer\n", 'the string thrown by response_for';
};

subtest 'an invalid answer fails before anything is sent' => sub {
    for my $handler (Local::NotAResponse->new, Local::AnswersWithAnApp->new) {
        my $res = get(throws(http_error(status_code => 404)), $handler);
        is $res->status, 500, 'the client can still send its 500';
        ok defined $res->exception, 'the caller sees the error';
    }
};

subtest 'an app that dies before returning a Future' => sub {
    my $app = sub { die http_error(status_code => 404) };
    is get($app)->status, 404, 'answered as an async one is';
};

subtest 'a message outside ASCII is sent as UTF-8' => sub {
    is get(throws(http_error(status_code => 404, client_message => "Gr\x{fc}\x{df}e")))->content,
        "Gr\xc3\xbc\xc3\x9fe", 'the UTF-8 bytes';
};

subtest 'only the layers outside it add to its answer' => sub {
    my $app = throws(http_error(status_code => 404));
    my $outside = PAGI::Test::Client->new(app => Local::AddHeader->new->wrap(PAGI::Middleware::ErrorHandler->new->wrap($app)));
    is $outside->get('/')->header('x-layer'), 'yes', 'a layer outside it: its header is on the 404';
    my $inside = PAGI::Test::Client->new(app => PAGI::Middleware::ErrorHandler->new->wrap(Local::AddHeader->new->wrap($app)));
    is $inside->get('/')->header('x-layer'), undef, 'a layer inside it: not';
};

subtest 'renderer gets the error by argument' => sub {
    for my $case (qw(sync ready pending)) {
        my $error = http_error(status_code => 503);
        my $gate = Future->new;
        $gate->fail($error) if $case eq 'ready';
        my $app = $case eq 'sync' ? sub { die $error } : sub { $gate };
        my ($ambient, $seen, @events);
        my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub {
            $ambient = $@;
            $seen = $_[0];
            return PAGI::Response::Text->new(status => 503, content => 'unavailable');
        });
        my $scope = { type => 'http', method => 'GET', 'pagi.connection' => PAGI::Test::ConnectionState->new };
        my $send = sub { push @events, $_[0]; return Future->done };
        my $future = $handler->wrap($app)->($scope, sub { Future->done }, $send);
        if ($case eq 'pending') {
            ok !$future->is_ready, 'still waiting for the application';
            is \@events, [], 'no answer yet';
            $gate->fail($error);
        }
        is $seen, exact_ref($error), "$case renderer receives the original exception";
        ok !ref($ambient), "$case renderer does not inherit the caught object in \$@";
        is $events[0]{status}, 503, "$case sent the status";
        is $events[-1]{type}, 'http.response.body', "$case sent the body before rethrow";
        ok $future->is_failed, "$case rethrows after the 503";
        is scalar($future->failure), exact_ref($error) if $future->is_failed;
    }
};

subtest 'a category that cannot be compared still reaches the renderer' => sub {
    my $category = Local::DatabaseError->new;
    my $app = sub { Future->fail("audit failed\n", $category, 'client_closed') };
    my $seen;
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub {
        $seen = shift;
        return PAGI::Response::Text->new(status => 409, content => 'conflict');
    });
    my $response = get($app, $handler);
    is $response->status, 409;
    isa_ok $seen, ['Future::Exception'];
    is $seen->category, exact_ref($category) if defined $seen;
};

done_testing;

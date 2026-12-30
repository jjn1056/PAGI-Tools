#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use Scalar::Util qw(refaddr);

use PAGI::Exception::HTTP;
use PAGI::Lifespan;
use PAGI::Middleware::ErrorHandler;
use PAGI::Test::Client;
use Test::Lib;
use PAGITest::BrokenException ();
use PAGITest::LowercaseHeaders;

# App that throws an exception
my $broken_app = async sub {
    my ($scope, $receive, $send) = @_;
    die "Something went terribly wrong at line 42\n";
};

# App that works normally
my $working_app = async sub {
    my ($scope, $receive, $send) = @_;

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [['content-type', 'text/plain']],
    });

    await $send->({
        type => 'http.response.body',
        body => 'OK',
        more => 0,
    });
};

# =============================================================================
# Default behavior: trap exceptions, return 500
# =============================================================================

subtest 'default: exception trapped, returns 500' => sub {
    my $client = PAGI::Test::Client->new(app => $broken_app);
    my $res = $client->get('/');

    is $res->status, 500, 'status is 500';
    is $res->text, 'Internal Server Error', 'body is error message';
    is $res->header('content-type'), 'text/plain', 'content-type is text/plain';
    like $res->exception, qr/Something went terribly wrong/, 'exception captured';
};

subtest 'default: working app has no exception' => sub {
    my $client = PAGI::Test::Client->new(app => $working_app);
    my $res = $client->get('/');

    is $res->status, 200, 'status is 200';
    is $res->text, 'OK', 'body is OK';
    ok !defined $res->exception, 'no exception';
};

subtest 'default: can use is_error on 500 response' => sub {
    my $client = PAGI::Test::Client->new(app => $broken_app);
    my $res = $client->get('/');

    ok $res->is_error, 'is_error is true';
    ok !$res->is_success, 'is_success is false';
};

# =============================================================================
# Explicit raise_app_exceptions => 0 (same as default)
# =============================================================================

subtest 'raise_app_exceptions => 0: exception trapped' => sub {
    my $client = PAGI::Test::Client->new(
        app => $broken_app,
        raise_app_exceptions => 0,
    );
    my $res = $client->get('/');

    is $res->status, 500, 'status is 500';
    like $res->exception, qr/Something went terribly wrong/, 'exception captured';
};

# =============================================================================
# raise_app_exceptions => 1: propagate exceptions
# =============================================================================

subtest 'raise_app_exceptions => 1: exception propagates' => sub {
    my $client = PAGI::Test::Client->new(
        app => $broken_app,
        raise_app_exceptions => 1,
    );

    my $died = 0;
    my $error;
    eval {
        $client->get('/');
    };
    if ($@) {
        $died = 1;
        $error = $@;
    }

    ok $died, 'request died';
    like $error, qr/Something went terribly wrong/, 'got original exception';
};

subtest 'raise_app_exceptions => 1: working app still works' => sub {
    my $client = PAGI::Test::Client->new(
        app => $working_app,
        raise_app_exceptions => 1,
    );
    my $res = $client->get('/');

    is $res->status, 200, 'status is 200';
    is $res->text, 'OK', 'body is OK';
};

# =============================================================================
# Different HTTP methods with exceptions
# =============================================================================

subtest 'exception handling works for all HTTP methods' => sub {
    my $client = PAGI::Test::Client->new(app => $broken_app);

    for my $method (qw(get post put patch delete head options)) {
        my $res = $client->$method('/');
        is $res->status, 500, "$method returns 500 on exception";
        ok defined $res->exception, "$method captures exception";
    }
};

# =============================================================================
# Exception with partial response (edge case)
# =============================================================================

subtest 'exception after response started' => sub {
    my $partial_app = async sub {
        my ($scope, $receive, $send) = @_;

        # Start response
        await $send->({
            type    => 'http.response.start',
            status  => 200,
            headers => [['content-type', 'text/plain']],
        });

        # Then die
        die "Oops, died mid-response\n";
    };

    my $client = PAGI::Test::Client->new(app => $partial_app);
    my $res = $client->get('/');

    is $res->status, 200, 'the accepted status stands';
    is $res->body, '', 'no substitute body';
    ok !$res->is_success;
    is $res->disconnect_reason, 'server_error';
    like $res->exception, qr/Oops, died mid-response/, 'exception captured';
};

# =============================================================================
# A failure after terminal state can affect the application result only.

for my $method (qw(get stream)) {
    subtest "$method never treats an app abort as a peer departure" => sub {
        my $client = PAGI::Test::Client->new(raise_app_exceptions => 1, app => async sub {
            my ($scope) = @_;
            $scope->{'pagi.connection'}->abort;
            await Future->fail("fault\n", 'pagi.disconnected', 'client_closed');
        });
        my $error = dies { $client->$method('/') };
        isa_ok $error, ['Future::Exception'];
        is [$error->category, $error->details], ['pagi.disconnected', 'client_closed'] if ref $error;
    };

    for my $case (
        [abort    => undef, '',     'app_abort',    0],
        [partial  => 200,   'part', 'server_error', 0],
        [complete => 200,   'part', undef,          1],
    ) {
        my ($end, $status, $body, $reason, $success) = @$case;
        subtest "$method keeps the $end outcome and the independent failure" => sub {
            for my $raise (0, 1) {
                my $client = PAGI::Test::Client->new(raise_app_exceptions => $raise, app => async sub {
                    my ($scope, $receive, $send) = @_;
                    if ($end eq 'abort') {
                        $scope->{'pagi.connection'}->abort;
                    } else {
                        await $send->({type => 'http.response.start', status => 200, headers => []});
                        await $send->({type => 'http.response.body', body => 'part', more => $end eq 'partial' ? 1 : 0});
                    }
                    await Future->fail("fault\n", 'audit.failed', 'client_closed', 'extra');
                });
                my ($result, $error);
                my $warnings = warnings { $error = dies { $result = $client->$method('/') } };
                if (!$raise) {
                    is $error, undef;
                    my $res = $method eq 'get' ? $result : $result->response;
                    ok $res, 'the response is available' or next;
                    is [$res->status, $res->body, $res->disconnect_reason], [$status, $body, $reason];
                    is $res->is_success ? 1 : 0, $success;
                    $error = $res->exception;
                }
                isa_ok $error, ['Future::Exception'];
                is [$error->category, $error->details], ['audit.failed', 'client_closed', 'extra'] if ref $error;
                is scalar @$warnings, (!$raise && $end eq 'complete' && $method eq 'get' ? 1 : 0);
            }
        };
    }
}

# Test: App returns without sending response (common async mistake)
# =============================================================================
#
# B2 ruling (PAGI-Tools alignment): Test::Client mirrors the server here --
# an app that never reaches a legal terminal state is an abnormal
# disconnect (server_error), not a hard die. It warns instead, the same way
# the real server would.
#
# A never-started response (the app sent nothing at all) additionally
# mirrors the server's "Application Produced No Response" backstop: the
# synthesized 500, not an empty 200.

subtest 'app returns without sending response synthesizes a 500' => sub {
    my (@events, $conn);
    my $empty_app = async sub {
        my ($scope, $receive, $send) = @_;
        $conn = $scope->{'pagi.connection'};
        $conn->on_complete(sub { push @events, 'complete' });
        $conn->on_disconnect(sub { push @events, "disc:$_[0]" });
        # Forgot to send anything!
        return;
    };

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };

    my $client = PAGI::Test::Client->new(app => $empty_app);
    my $res = $client->get('/');

    is $res->status, 500, 'synthesized 500, mirroring the server no-response backstop';
    is \@events, ['disc:server_error'], 'on_disconnect(server_error) fires; on_complete does not';
    is scalar(@warnings), 1, 'exactly one warning';
    like $warnings[0], qr/incomplete/i, 'warning documents the incomplete response';
};

subtest 'app with only response.start (no body) still works' => sub {
    # Edge case: response.start sent but no body - this should work
    # (some responses like 204 No Content don't need a body)
    my $start_only_app = async sub {
        my ($scope, $receive, $send) = @_;

        await $send->({
            type    => 'http.response.start',
            status  => 204,
            headers => [],
        });

        await $send->({
            type => 'http.response.body',
            body => '',
        });
    };

    my $client = PAGI::Test::Client->new(app => $start_only_app);
    my $res = $client->get('/');

    is $res->status, 204, 'status is 204';
};

sub fails_after_ok {
    my ($error) = @_;
    return async sub {
        my ($scope, $receive, $send) = @_;
        await $send->({type => 'http.response.start', status => 200, headers => []});
        await $send->({type => 'http.response.body', body => 'ok', more => 0});
        die $error;
    };
}

subtest 'a completed reply survives a broken diagnostic' => sub {
    my $marker = '[unprintable Local::DatabaseError]';
    for my $case (
        [503, 'Service Unavailable', "503 Service Unavailable (cause: $marker)"],
        [200, 'ok', $marker],
    ) {
        my ($status, $body, $diagnostic) = @$case;
        for my $raise (0, 1) {
            my $bad = Local::DatabaseError->new;
            my $thrown = $status == 503
                ? PAGI::Exception::HTTP->new(status_code => 503, cause => $bad) : $bad;
            my $app = $status == 503
                ? PAGI::Middleware::ErrorHandler->new->wrap(async sub { die $thrown })
                : fails_after_ok($thrown);
            my %opts = $raise ? (raise_app_exceptions => 1) : ();
            my $client = PAGI::Test::Client->new(app => $app, %opts);
            my @warnings;
            local $SIG{__WARN__} = sub { push @warnings, $_[0] };
            my $res = eval { $client->get('/') };
            my $caught = $@;
            if ($raise) {
                is $caught, exact_ref($thrown), "rethrow the original error after $status";
                is \@warnings, [];
                is $bad->{calls}, 0;
            } else {
                is $caught, '', "return the completed $status" or next;
                is [$res->status, $res->body], [$status, $body];
                is $res->exception, exact_ref($thrown);
                is scalar(@warnings), 1;
                is index($warnings[0], "exception after response completed: $diagnostic"), 0;
                is $bad->{calls}, 1;
            }
        }
    }
};

subtest 'a warning handler can still fail' => sub {
    my $client = PAGI::Test::Client->new(app => fails_after_ok(Local::DatabaseError->new));
    my $handler_error = bless {}, 'Local::WarningError';
    local $SIG{__WARN__} = sub { die $handler_error };
    is dies { $client->get('/') }, exact_ref($handler_error);
};

subtest 'a throw before start needs no warning' => sub {
    my $bad = Local::DatabaseError->new;
    my $client = PAGI::Test::Client->new(app => async sub { die $bad });
    my $res;
    is warnings { $res = $client->get('/') }, [];
    is $res->status, 500;
    is $res->exception, exact_ref($bad);
    is $bad->{calls}, 0;
};

package Local::CallbackError {
    use overload '""' => sub { die "formatter died\n" }, fallback => 1;
}

# Leave each transport open until the client finishes the callback.
my $open_app = async sub {
    my ($scope, $receive, $send) = @_;
    if ($scope->{type} eq 'websocket') {
        await $receive->();
        await $send->({type => 'websocket.accept'});
        await $receive->();
    } elsif ($scope->{type} eq 'sse') {
        await $send->({type => 'sse.start', status => 200, headers => []});
        while ((await $receive->())->{type} ne 'sse.disconnect') {}
    } else {
        await $send->({type => 'http.response.start', status => 200, headers => []});
        await $send->({type => 'http.response.body', body => 'partial', more => 1});
        await $scope->{'pagi.connection'}->disconnect_future;
    }
};

sub check_callback {
    my ($method, $throws) = @_;
    my ($handle, $calls, $shutdown);
    my $thrown = bless {}, 'Local::CallbackError';
    my $callback = sub {
        $handle = shift;
        ++$calls;
        die $thrown if $throws;
        return 0;
    };
    my $invoke;
    if ($method eq 'run') {
        my $wrapped = PAGI::Lifespan->wrap($working_app, shutdown => sub { ++$shutdown });
        $invoke = sub { PAGI::Test::Client->run($wrapped, $callback) };
    } else {
        my $client = PAGI::Test::Client->new(app => $open_app);
        $invoke = sub { $client->$method('/', $callback) };
    }

    local $SIG{ALRM} = sub { die "timeout during $method\n" };
    alarm 10;
    if ($throws) {
        my $ok = eval { $invoke->(); 1 };
        my $caught = $@;
        alarm 0;
        ok !$ok, "$method callback died";
        # exact_ref itself invokes the object's overload.
        is refaddr($caught), refaddr($thrown), "$method rethrows the original object";
    } else {
        my $outer = bless {}, 'Local::Outer';
        my ($result, $after);
        { local $@ = $outer; $result = $invoke->(); $after = $@ }
        alarm 0;
        is $after, exact_ref($outer), "$method preserves the enclosing exception";
        is $result, '', 'run keeps its empty success result' if $method eq 'run';
    }
    is $calls, 1, "$method callback ran once";
    if ($method eq 'run') {
        is $shutdown, 1, 'shutdown ran once';
    } else {
        ok $handle->is_closed, "$method transport closed";
    }
}

subtest 'successful calls preserve the enclosing exception' => sub {
    my $client = PAGI::Test::Client->new(app => $working_app);
    my $outer = bless {}, 'Local::Outer';
    my ($response, $after);
    { local $@ = $outer; $response = $client->get('/'); $after = $@ }
    is $after, exact_ref($outer), 'GET preserves the enclosing exception';
    is $response->status, 200;
    check_callback($_, 0) for qw(run websocket sse stream);
};

subtest 'cleanup precedes rethrow' => sub {
    for my $method (qw(run websocket sse stream)) {
        subtest $method => sub { check_callback($method, 1) };
    }
};

subtest 'unprintable disconnect metadata cannot hide a completed response' => sub {
    for my $failure ([Local::DatabaseError->new, 'client_closed'],
                     ['pagi.disconnected', Local::DatabaseError->new]) {
        my $app = async sub {
            my ($scope, $receive, $send) = @_;
            await $send->({type => 'http.response.start', status => 200, headers => []});
            await $send->({type => 'http.response.body', body => 'ok'});
            await Future->fail("audit failed\n", @$failure);
        };
        my $client = PAGI::Test::Client->new(app => $app);
        my $res;
        like warning { $res = $client->get('/') }, qr/exception after response completed: audit failed/;
        is [$res->status, $res->body], [200, 'ok'];
        isa_ok $res->exception, ['Future::Exception'];
        is $res->exception->message, "audit failed\n";
    }
};

subtest 'a failed reason comparison after peer loss preserves the audit failure' => sub {
    my $reason = Local::DatabaseError->new;
    my $client = PAGI::Test::Client->new(app => async sub {
        my ($scope) = @_;
        await $scope->{'pagi.connection'}->end_future;
        await Future->fail("audit failed\n", 'pagi.disconnected', $reason);
    });
    my $stream = $client->stream('/');
    $stream->close;
    my $res = $stream->response;
    is $res->disconnect_reason, 'client_closed';
    is $res->exception->message, "audit failed\n";
    my ($detail) = $res->exception->details;
    is $detail, exact_ref($reason);
};

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use PAGI::Middleware::AccessLog;
use PAGI::Middleware::BodyLimit;
use PAGI::Middleware::ErrorHandler;
use PAGI::Response::Text;
use PAGI::Exception::HTTP;

package Local::Answer {
    use parent -norequire, 'PAGI::Middleware::ErrorHandler';
    sub response_for {
        ++$_[0]{attempts};
        return PAGI::Response::Text->new(status => 400, content => 'invalid import');
    }
}

my @lost = ("gone\n", 'pagi.disconnected', 'client_closed', 'extra');
my @audit = ("client_closed\n", 'audit', 'failed', 'extra');
sub scope {
    return { type => 'http', method => 'POST', path => '/import', headers => [],
             'pagi.connection' => PAGI::Test::ConnectionState->new };
}

for my $order ('none', 'log', 'handler', 'log handler', 'handler log') {
    subtest "interrupted upload with $order" => sub {
        my $scope = scope();
        my $pending = Future->new;
        my @reads = (Future->done({type => 'http.request', body => 'row', more => 1}), $pending);
        my (@actions, @lines);
        my $errors = Local::Answer->new;
        my $app = async sub {
            my (undef, $receive) = @_;
            my $event = await $receive->();
            push @actions, 'append';
            await $receive->();
        };
        $app = PAGI::Middleware::BodyLimit->new(max_bytes => 100)->wrap($app);
        for my $layer (split / /, $order) {
            $app = $errors->wrap($app) if $layer eq 'handler';
            $app = PAGI::Middleware::AccessLog->new(
                format => 'common', logger => sub { push @lines, @_ },
            )->wrap($app) if $layer eq 'log';
        }
        my $transaction = async sub {
            my $ok = eval { await $app->(@_); 1 };
            my $error = $@;
            push @actions, $ok ? 'commit' : 'rollback';
            die $error unless $ok;
        };
        my $result = $transaction->($scope, sub { shift @reads }, sub { die 'unexpected send' });
        is \@actions, ['append'];
        $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
        $pending->fail(@lost);
        is [$result->failure], \@lost, 'every wrapper preserves all details';
        is \@actions, [qw(append rollback)], 'transaction sees the failure';
        ok !$errors->{attempts}, 'no attempt to replace the reply';
        if ($order =~ /log/) {
            is scalar @lines, 1;
            like $lines[0], qr/" 0 0 aborted=client_closed\n$/, 'no invented status';
        }
    };
}

for my $side (qw(input output)) {
    for my $fail (0, 1) {
        subtest "$side audit after the bare operation, failure=$fail" => sub {
            my $scope = scope();
            my $gate = Future->new;
            my @lines;
            my $log = PAGI::Middleware::AccessLog->new(
                format => 'common', logger => sub { push @lines, @_ });
            my $errors = Local::Answer->new;
            my $app = $errors->wrap($log->wrap(async sub {
                my (undef, $receive, $send) = @_;
                if ($side eq 'input') {
                    my $event = await $receive->();
                    is $event->{body}, 'last';
                } else {
                    await $send->({type => 'http.response.start', status => 200});
                    await $send->({type => 'http.response.body', body => 'abc', more => 1});
                }
            }));
            my $result = $app->($scope, async sub {
                my $event = {type => 'http.request', body => 'last'};
                await $gate;
                return $event;
            }, async sub {
                return if $_[0]{type} eq 'http.response.start';
                await $gate;
            });
            $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
            ok !$result->is_ready && !$gate->is_ready;
            $fail ? $gate->fail(@audit) : $gate->done;
            if ($fail) { is [$result->failure], \@audit }
            else { ok $result->is_done }
            ok !$errors->{attempts};
            is scalar @lines, 1;
            my $seen = $side eq 'input' ? '0 0' : '200 3';
            like $lines[0], qr/" $seen aborted=client_closed\n$/;
        };
    }
}

subtest 'a disconnected upstream cannot be turned into a local error page' => sub {
    my $errors = Local::Answer->new;
    my $result = $errors->wrap(sub { Future->fail(@lost) })->(scope(), undef, sub { die });
    is [$result->failure], \@lost;
    ok !$errors->{attempts};
};

subtest 'the logger records its own side of a status rewrite' => sub {
    my @lines;
    my $logged = PAGI::Middleware::AccessLog->new(
        format => 'common', logger => sub { push @lines, @_ },
    )->wrap(async sub { await PAGI::Response::Text->new(content => 'abc')->call(@_) });
    my $client = PAGI::Test::Client->new(app => sub {
        my ($scope, $receive, $send) = @_;
        return $logged->($scope, $receive, sub {
            my ($event) = @_;
            return $send->($event->{type} eq 'http.response.start' ? {%$event, status => 202} : $event);
        });
    });
    is $client->get('/')->status, 202;
    like $lines[0], qr/" 200 3\n$/;
};

subtest 'disconnects bypass the renderer even if the connection and receive disagree' => sub {
    my $attempts = 0;
    my $handler = PAGI::Middleware::ErrorHandler->new(renderer => sub { ++$attempts; return });
    my $app = $handler->wrap(async sub { await $_[1]->() });
    my $send = sub { die 'unexpected reply' };
    my $lost_read = $app->(scope(), sub { Future->fail(@lost) }, $send);
    is [$lost_read->failure], \@lost;

    my $scope = scope();
    $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
    my $error = PAGI::Exception::HTTP->new(status_code => 400);
    my $after_disconnect = $app->($scope, sub { die $error }, $send);
    is scalar($after_disconnect->failure), exact_ref($error);
    is $attempts, 0, 'no renderer when a reply is impossible';
};

subtest 'a failed write while rendering a 413 keeps its category' => sub {
    my $scope = scope();
    my $app = PAGI::Middleware::ErrorHandler->new->wrap(
        PAGI::Middleware::BodyLimit->new(max_bytes => 2)->wrap(async sub { await $_[1]->() })
    );
    my $result = $app->($scope, sub { Future->done({type => 'http.request', body => 'abc'}) }, sub {
        is $_[0]{status}, 413;
        $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
        return Future->fail(@lost);
    });
    is [$result->failure], \@lost;
};

subtest 'loss of the error reply preserves the original 5xx failure' => sub {
    my $scope = scope();
    my $error = PAGI::Exception::HTTP->new(status_code => 503);
    my $app = PAGI::Middleware::ErrorHandler->new->wrap(async sub { die $error });
    my $result = $app->($scope, undef, sub {
        $scope->{'pagi.connection'}->_mark_disconnected('client_closed');
        return Future->fail(@lost);
    });
    is scalar $result->failure, exact_ref($error);
};

subtest 'a middleware observer rethrows and application recovery can await' => sub {
    plan skip_all => 'POD recipes use signatures on Perl 5.40' if $] < 5.040;
    require PAGI::Response::Stream;
    for my $module (qw(PAGI/Middleware/ErrorHandler.pm PAGI/Response/Stream.pm)) {
        open my $fh, '<', $INC{$module} or die $!;
        my $pod = do { local $/; <$fh> };
        my ($block) = $pod =~ /^(    async sub (?:observe_request|serve_report) .*?^    \})/ms;
        die "missing recipe in $module" unless $block;
        eval "use feature qw(signatures);\n$block\n";
        die $@ if $@;
    }
    for my $mode (qw(disconnect cleanup_error audit)) {
        my $gate = Future->new;
        my @actions;
        my $work = $mode eq 'audit' ? Future->fail(@audit) : Future->fail(@lost);
        my $observed = observe_request($work, sub { push @actions, shift });
        is [$observed->failure], $mode eq 'audit' ? \@audit : \@lost;
        my $handled = serve_report($observed, sub { push @actions, 'discard'; $gate });
        if ($mode eq 'audit') {
            is \@actions, [];
            is [$handled->failure], \@audit;
            next;
        }
        ok !$handled->is_ready;
        is \@actions, [qw(client_closed discard)];
        if ($mode eq 'cleanup_error') {
            $gate->fail(@audit);
            is [$handled->failure], \@audit;
        } else {
            $gate->done;
            ok $handled->is_done;
        }
    }
};

done_testing;

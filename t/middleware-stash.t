use v5.24;
use warnings;
use Test2::V0;
use Future ();
use PAGI::Middleware::Stash;
use PAGI::Stash qw(stash);
use PAGI::Utils qw(with_middleware);

subtest 'each request or stream has its own stash' => sub {
    my $app = PAGI::Middleware::Stash->new->wrap(sub {
        my ($scope) = @_;
        return Future->done($scope);
    });
    for my $type (qw(http websocket sse)) {
        my $outer = { type => $type };
        my $first = $app->($outer, undef, undef)->get;
        stash($first)->set(id => 1);
        ok !exists $outer->{'pagi.stash'}, "original $type scope untouched";
        my $second = $app->($outer, undef, undef)->get;
        ok !stash($second)->exists('id'), "fresh $type stash";
    }
    my $lifespan = { type => 'lifespan' };
    is $app->($lifespan, undef, undef)->get, exact_ref($lifespan), 'lifespan passes through';
    ok !exists $lifespan->{'pagi.stash'};
};

subtest 'nested stacks keep a framework stash and the original Future' => sub {
    my $data = { user => 'alice' };
    my $scope = { type => 'http', 'pagi.stash' => $data };
    my $pending = Future->new;
    my $app = with_middleware(
        sub {
            my ($inner) = @_;
            is stash($inner)->get('user'), 'alice';
            stash($inner)->set(order_id => 42);
            return $pending;
        },
        PAGI::Middleware::Stash->new,
        PAGI::Middleware::Stash->new,
    );
    my $work = $app->($scope, undef, undef);
    is $work, exact_ref($pending);
    $pending->done;
    is $data, { user => 'alice', order_id => 42 };
};

subtest 'the logger sees what a mounted handler stored, only for that request' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/middleware/stash.pl' or die $@ || $!;
    my $http = PAGI::Test::Client->new(app => $app);
    my $log = warnings {
        is $http->get('/orders/42')->status, 200;
        is $http->get('/orders/99')->status, 404;
    };
    is $log, ["order=42\n", "order=-\n"];
};

done_testing;

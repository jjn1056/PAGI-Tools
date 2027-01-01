use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Auth;
use PAGI::Middleware::Authentication;
use PAGI::Middleware::ErrorHandler;
use PAGI::Test::Client;

package Local::Result { use parent -norequire, 'PAGI::Auth' }
package Local::Backend { sub authenticate { PAGI::Auth->anonymous } }

my $class = 'PAGI::Middleware::Authentication';
my $alice = Local::Result->authenticated(user => 'alice', scopes => ['write']);
my $guest = PAGI::Auth->anonymous(failure => 'invalid_token');

subtest 'the backend contract is a coderef' => sub {
    like dies { $class->new }, qr/backend/;
    for my $bad (undef, 'login', bless({}, 'Local::Backend')) {
        like dies { $class->new(backend => $bad) }, qr/backend/;
    }
};

subtest 'overlapping checks finish in either order and leave the outer scopes intact' => sub {
    my @gates = (Future->new, Future->new);
    my @scopes = map {
        +{type => 'http', path => '/', headers => [['cookie', "id=$_"]], state => {}}
    } 0, 1;
    my ($calls, $reads, $sends) = (0, 0, 0);
    my $receive = sub { ++$reads; die 'unexpected read' };
    my $send = sub { ++$sends; die 'unexpected send' };
    my $mw = $class->new(backend => sub {
        my $conn = shift;
        my $idx = $calls++;
        ok defined(wantarray) && !wantarray, 'scalar context';
        is scalar @_, 0, 'only the connection';
        is ref($conn), 'PAGI::HTTPConnection';
        is $conn->scope, exact_ref($scopes[$idx]);
        is $conn->cookie('id'), "$idx";
        return $gates[$idx];
    });
    my @seen;
    my $app = $mw->wrap(sub {
        my ($child, $read, $write) = @_;
        is $read, exact_ref($receive);
        is $write, exact_ref($send);
        push @seen, $child;
        return Future->done;
    });
    my @pending = map { $app->($_, $receive, $send) } @scopes;
    ok !$pending[0]->is_ready && !$pending[1]->is_ready;
    is [$calls, $reads, $sends, scalar @seen], [2, 0, 0, 0];
    $gates[1]->done($guest);
    $pending[1]->get;
    ok !$pending[0]->is_ready;
    $gates[0]->done($alice);
    $pending[0]->get;
    is [map { PAGI::Auth->from($_) } @seen], [exact_ref($guest), exact_ref($alice)];
    is $seen[1]{state}, exact_ref($scopes[0]{state});
    ok !exists $_->{'pagi.auth'} for @scopes;
    is [$reads, $sends], [0, 0];
};

subtest 'inner results replace grants only for inner layers' => sub {
    my $inner = $class->new(backend => sub {
        is(PAGI::Auth->from($_[0]), exact_ref($alice));
        return $guest;
    })->wrap(sub {
        my $auth = PAGI::Auth->from($_[0]);
        is $auth, exact_ref($guest);
        ok !$auth->has_scope('write');
        return Future->done;
    });
    my $app = $class->new(backend => sub { $alice }, app => sub {
        $inner->(@_)->get;
        is(PAGI::Auth->from($_[0]), exact_ref($alice));
        return Future->done;
    })->to_app;
    $app->({type => 'http'}, undef, undef)->get;
};

subtest 'invalid results never dispatch or touch the wire' => sub {
    my ($apps, $reads, $sends) = (0, 0, 0);
    for my $bad (undef, {}, Future->done, Future->done(undef), Future->done($alice, $guest)) {
        my $run = $class->new(backend => sub { $bad })->wrap(sub { ++$apps; Future->done });
        like dies { $run->({type => 'http'}, sub { ++$reads }, sub { ++$sends })->get },
            qr/PAGI::Auth/;
    }
    is [$apps, $reads, $sends], [0, 0, 0];
};

subtest 'only request and stream scopes authenticate' => sub {
    my @seen;
    my $app = $class->new(backend => sub { die 'unexpected backend' })->wrap(sub {
        push @seen, $_[0];
        return Future->done;
    });
    for my $type ('lifespan', 'custom') {
        my $scope = {type => $type};
        $app->($scope, undef, undef)->get;
        is $seen[-1], exact_ref($scope);
    }
};

subtest 'failures propagate unchanged from either side of dispatch' => sub {
    my $error = bless {}, 'Local::Outage';
    my @lost = ("gone\n", 'pagi.disconnected', 'client_closed', 'extra');
    my ($reads, $sends) = (0, 0);
    my @args = ({type => 'http'}, sub { ++$reads }, sub { ++$sends });
    for my $side ('backend', 'app') {
        my $run = sub {
            my $fail = shift;
            my $backend = $side eq 'backend' ? $fail : sub { $alice };
            my $app = $side eq 'app' ? $fail : sub { die 'must not dispatch' };
            return $class->new(backend => $backend)->wrap($app)->(@args);
        };
        is dies { $run->(sub { die $error })->get }, exact_ref($error), "$side exception";
        is dies { $run->(sub { Future->fail($error) })->get }, exact_ref($error), "$side failure";
        is [$run->(sub { Future->fail(@lost) })->failure], \@lost, "$side disconnect";
    }
    is [$reads, $sends], [0, 0];

    my $auth = $class->new(backend => sub {
        PAGI::Exception::HTTP->throw(status_code => 400, client_message => 'Malformed field');
    });
    my $app = PAGI::Middleware::ErrorHandler->new->wrap($auth->wrap(sub { die 'unexpected' }));
    my $response = PAGI::Test::Client->new(app => $app)->get('/');
    is [$response->status, $response->text], [400, 'Malformed field'];
};

done_testing;

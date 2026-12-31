use v5.24;
use warnings;
use Test2::V0;
use Future;
use JSON::MaybeXS qw(decode_json);
use Role::Tiny ();
use PAGI::Middleware::TrustedHosts;
use PAGI::Middleware::ReverseProxy;
use PAGI::Middleware::HTTPSRedirect;
use PAGI::Middleware::Stash;
use PAGI::Response::JSON;
use PAGI::Response::Text;

like dies { Role::Tiny->apply_roles_to_package('Local::Missing', 'PAGI::Middleware::Role::BadRequest') },
    qr/refuse/, 'the consumer supplies the accessor';
for my $class (qw(PAGI::Middleware PAGI::Middleware::Stash)) {
    ok !$class->can('bad_request') && !$class->can('refuse'), "$class stays independent";
}

my @calls;
my $json = sub {
    my ($scope, $reason) = @_;
    push @calls, [$scope, $reason, scalar @_, defined(wantarray) && !wantarray ? 1 : 0];
    return PAGI::Response::JSON->new(status => 400, content => {error => $reason});
};
my $error = bless {}, 'Local::Failure';
my @lost = ("gone\n", 'pagi.disconnected', 'client_closed');
my $never = sub { die 'unexpected call' };
my @cases = (
    ['HTTPSRedirect', {}, 'invalid_host', {headers => [], server => ['testserver', 80]}],
    ['HTTPSRedirect', {}, 'invalid_target', {path => undef}],
    ['ReverseProxy', {trusted_proxies => ['127.0.0.1']}, 'invalid_scheme',
        {headers => [['X-Forwarded-For', '203.0.113.9'], ['X-Forwarded-Proto', 'ftp']]}],
    ['ReverseProxy', {trusted_proxies => ['127.0.0.1']}, 'invalid_client',
        {headers => [['X-Forwarded-For', 'bad']]}],
    ['TrustedHosts', {hosts => ['shop.test']}, 'invalid_host', {headers => [['Host', 'other.test']]}],
);

subtest 'refuse must be a callback at construction' => sub {
    my $response = PAGI::Response::Text->new(status => 400, content => 'no');
    my %checked;
    for my $case (@cases) {
        my ($name, $options) = @$case;
        next if $checked{$name}++;
        my $class = "PAGI::Middleware::$name";
        for my $value (0, $response) {
            like dies { $class->new(%$options, refuse => $value) }, qr/refuse/, "$name rejects a non-callback";
        }
        ok lives { $class->new(%$options, refuse => undef) }, "$name accepts the default";
    }
};

for my $case (@cases) {
    my ($name, $options, $reason, $changes) = @$case;
    my $class = "PAGI::Middleware::$name";
    for my $type (qw(http sse websocket)) {
        next if $type eq 'websocket' && $name eq 'HTTPSRedirect';
        subtest "$name $type $reason" => sub {
            my $scope = { type => $type, client => ['127.0.0.1', 4444], path => '/',
                          headers => [['host','shop.test']], %$changes };
            for my $cb ($json, undef, sub { return }, sub { return undef }) {
                @calls = ();
                my $mw = $class->new(%$options, app => $never, ($cb ? (refuse => $cb) : ()));
                my @events;
                $mw->call($scope, $never, sub { push @events, $_[0]; Future->done })->get;
                is [map { $_->{type} } @events], [qw(http.response.start http.response.body)];
                is $events[0]{status}, 400;
                is $events[1]{more}, 0;
                if ($cb && $cb == $json) {
                    is \@calls, [[exact_ref($scope), $reason, 2, 1]], 'once, in scalar context';
                    is decode_json($events[1]{body}), {error => $reason};
                } else {
                    is $events[1]{body}, 'Bad Request';
                }
            }
            my $sent = 0;
            my $mw = $class->new(%$options, app => $never, refuse => sub { die $error });
            is dies { $mw->call($scope, $never, sub { ++$sent; Future->done })->get },
                exact_ref($error), 'callback error escapes';
            is $sent, 0;

            for my $failure ([], [$error], \@lost) {
                my $gate = Future->new;
                my @events;
                my $app = $class->new(%$options)->wrap($never);
                my $result = $app->($scope, $never, sub {
                    push @events, $_[0];
                    return $_[0]{type} eq 'http.response.start' ? Future->done : $gate;
                });
                ok !$result->is_ready, 'waits for the final send';
                if (@$failure) {
                    $gate->fail(@$failure);
                    is [$result->failure], @$failure == 1 ? [exact_ref($error)] : \@lost;
                } else {
                    $gate->done;
                    ok $result->is_done;
                }
                is scalar @events, 2, 'one answer, no retry';
            }
        };
    }
    for my $type (qw(http sse websocket lifespan other)) {
        my $scope = {type => $type, scheme => 'https', headers => [['host','shop.test']]};
        delete $scope->{headers} if $type eq 'lifespan' || $type eq 'other';
        my $gate = Future->new;
        my $app = $class->new(%$options, refuse => $never)->wrap(sub {
            is [@_], [exact_ref($scope), exact_ref($never), exact_ref($never)], "$name passes $type through";
            return $gate;
        });
        my $result = $app->($scope, $never, $never);
        ok !$result->is_ready;
        $gate->fail($error);
        is scalar $result->failure, exact_ref($error), 'original downstream failure';
    }
}
done_testing;

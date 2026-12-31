use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Middleware::TrustedHosts;
use PAGI::Response;
use PAGI::Response::Text;
use PAGI::Test::Client;

my $class = 'PAGI::Middleware::TrustedHosts';
for my $bad (undef, [], 'shop.test', {}, [undef], [[]], [''], ['*'], ['*.'], ['a.*.test'],
             ['shop.test', 'a..b'], ['x@y'], ['a:65536'], ['*.192.0.2.1:80'], ['*.[::1]']) {
    like dies { $class->new(hosts => $bad) }, qr/hosts/, 'invalid allowlist';
}
like dies { $class->new }, qr/hosts/, 'hosts required';
for my $option (qw(allow_empty host)) {
    like dies { $class->new(hosts => ['shop.test'], $option => 1) }, qr/unknown option/;
}

my $guard = $class->new(hosts => ['shop.test', '*.Example.com', '*.api.test:8443',
                                  '[2001:db8::1]:443', 'secure.test:443']);
my $client = PAGI::Test::Client->new(app => $guard->wrap(PAGI::Response->new(status => 204)));
for my $host ('SHOP.test', 'a.b.Example.com', 'x.api.test:8443', 'secure.test:443', '[2001:DB8::1]:443') {
    is $client->get('/', headers => {Host => $host})->status, 204, "allowed $host";
}
for my $host ('shop.test:80', 'shop.test:443', 'secure.test', 'example.com', 'badexample.com',
              'a.example.com.evil', 'a.example.com:80', 'x.api.test', 'x.api.test:08443',
              '[2001:db8::1]', "shop.te\xDFt") {
    is $client->get('/', headers => {Host => $host})->status, 400, 'name and port must match';
}

package Local::Policy {
    use parent -norequire, 'PAGI::Middleware::TrustedHosts';
    use Class::Tiny qw(status);
    sub bad_request {
        my ($self, $scope, $reason) = @_;
        return $self->SUPER::bad_request($scope, $reason) if $scope->{path} eq '/default';
        return PAGI::Response::Text->new(status => $self->status, content => $reason);
    }
}

my $calls = 0;
my $custom = Local::Policy->new(hosts => ['shop.test'], status => 403, refuse => sub { ++$calls; return });
for my $mw ($guard, $custom) {
    my $c = PAGI::Test::Client->new(app => $mw->wrap(sub { die 'reached app' }));
    for my $res ($c->get('/'), $c->sse('/'), $c->websocket('/')->response) {
        is [$res->status, $res->text], $mw == $guard ? [400, 'Bad Request'] : [403, 'invalid_host'];
    }
}
is $calls, 0, 'an override gets first choice';
is $client->get('/')->status, 400;
$client = PAGI::Test::Client->new(app => $custom->to_app);
is $client->get('/default')->status, 400;
is $calls, 1, 'SUPER delegates to the callback';

for my $type (qw(http sse websocket)) {
    for my $headers ([], [['Host','shop.test'],['host','shop.test']], [['Host','bad host']]) {
        my $scope = { type => $type, server => ['shop.test', 80], headers => $headers };
        my @before = map { [@$_] } @$headers;
        my @events;
        $guard->call($scope, sub { die }, sub { push @events, $_[0]; Future->done })->get;
        is $events[0]{status}, 400, "$type requires one valid Host even with server";
        is $scope->{headers}, \@before;
    }
}
done_testing;

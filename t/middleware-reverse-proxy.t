use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Middleware::ReverseProxy;

my $class = 'PAGI::Middleware::ReverseProxy';
my $loopback = '127.0.0.1';
my $socket = '/run/shop.sock';
my $xff = 'X-Forwarded-For';
my $proto = 'X-Forwarded-Proto';
my $outside = '203.0.113.9';
my $never = sub { die 'unexpected call' };

for my $bad (undef, [], {}, $loopback, [undef], [[]], [''], ['localhost'], ['run/shop.sock'],
             ['192.0.2.1/33'], ['::1/129'], ['::1/-1'], ['::1/'], ['127.0.0.1:80'],
             ['192.0.2.001'], ["192.0.2.1\0extra"], ['2001:db8::1%en0'], ["$socket\0"]) {
    like dies { $class->new(trusted_proxies => $bad) }, qr/trusted_proxies/, 'invalid proxy setting';
}
like dies { $class->new }, qr/trusted_proxies/, 'no implicit trust';
for my $name (qw(trust_all trusted_proxy)) {
    like dies { $class->new(trusted_proxies => [$loopback], $name => 1) }, qr/unknown option/;
}

sub forwarded {
    my ($rules, $scope) = @_;
    my $seen;
    my $app = $class->new(trusted_proxies => $rules, refuse => $never)
        ->wrap(sub { $seen = $_[0]; Future->done });
    $app->($scope, $never, $never)->get;
    return $seen;
}

for my $case (
    ['192.0.2.128/25', '192.0.2.127', 0], ['192.0.2.128/25', '192.0.2.128', 1],
    ['2001:db8::/127', '2001:db8::1', 1], ['2001:db8::/127', '2001:db8::2', 0],
    ['::1/128', '0:0:0:0:0:0:0:1', 1], ['::1/128', '::2', 0],
    ['0.0.0.0/0', '192.0.2.20', 1], ['0.0.0.0/0', '::ffff:192.0.2.20', 0],
    ['::/0', '::ffff:192.0.2.20', 1], ['::/0', '192.0.2.20', 0],
    ['192.0.2.20/32', '192.0.2.20', 1], ['192.0.2.20/32', '192.0.2.21', 0],
    ['192.0.2.20', '::ffff:192.0.2.20', 0], ['::ffff:192.0.2.20', '192.0.2.20', 0],
    ['192.0.2.20', "192.0.2.20\0extra", 0],
) {
    my ($rule, $peer, $trusted) = @$case;
    my $scope = {type => 'http', client => [$peer, 4444], headers => [[$xff, $outside]]};
    my $seen = forwarded([$rule], $scope);
    is $seen->{client}, $trusted ? [$outside, 0] : [$peer, 4444], "$rule checks the connected peer";
}

for my $case ({}, {server => ['/other.sock', undef]}, {server => [$socket, 80]},
              {server => [$socket, undef], client => [$outside, 5000]}) {
    my $scope = {type => 'http', headers => [[$xff, 'bad']], %$case};
    is forwarded([$socket], $scope), exact_ref($scope), 'missing client alone gives no trust';
}
my $unix = forwarded([$socket], {type => 'http', server => [$socket, undef], headers => [[$xff, $outside]]});
is $unix->{client}, [$outside, 0], 'exact Unix listener';
ok !exists $unix->{'pagi.original_client'}, 'no original pair on Unix';

for my $type (qw(http sse websocket)) {
    my $scope = {type => $type, client => [$loopback, 4444], headers => [[$xff, 'bad'], [$proto, 'bad']]};
    is forwarded(['10.0.0.0/8'], $scope), exact_ref($scope), "$type ignores untrusted fields";
    for my $headers ([[$xff, "$outside, 10.0.0.5"]], [[$xff, $outside], ['x-forwarded-for','10.0.0.5']]) {
        $scope->{headers} = $headers;
        for my $row (
            [[$loopback, '10.0.0.0/8'], [$outside, 0]],
            [[$loopback],               ['10.0.0.5', 0]],
            [['10.0.0.0/8'],            [$loopback, 4444]],
        ) {
            my ($rules, $expected) = @$row;
            my $seen = forwarded($rules, $scope);
            is $seen->{client}, $expected, "$type chooses the nearest untrusted hop";
            is $scope->{client}, [$loopback, 4444], 'peer is untouched';
            if ($expected->[1] == 0) {
                is $seen->{'pagi.original_client'}, exact_ref($scope->{client});
                isnt $seen->{client}, exact_ref($scope->{client});
                isnt $seen, exact_ref($scope);
            }
        }
    }
}

my $rules = [$loopback, '10.0.0.0/8', '192.0.2.20'];
my $peer = [$loopback, 4433];
for my $case (
    ["bad, $outside, 10.0.0.5", $outside], ['10.0.0.4, 10.0.0.5', '10.0.0.4'],
    ["$outside, ::ffff:192.0.2.20", '::ffff:192.0.2.20'],
    ["\t 2001:db8::2 \t, 10.0.0.5", '2001:db8::2'],
) {
    my $scope = {type => 'http', client => $peer, headers => [[$xff, $case->[0]]]};
    is forwarded($rules, $scope)->{client}, [$case->[1], 0], "stop at $case->[1]";
}
for my $bad ('', ' ', "a,", "$outside,", 'bad, 10.0.0.5', "192.0.2.1\0extra",
             "192.0.2.1:45", '2001:db8::1%en0', '[::1]', "1.2.3.4\xA0", "\x851.2.3.4",
             '192.0.2.001', "1.2.3.4\xC3\xA0", "1.2.3.4\xC9", "1.2.3.4\n") {
    my $scope = {type => 'http', client => $peer, headers => [[$xff, $bad]]};
    my @events;
    $class->new(trusted_proxies => $rules, app => $never)
        ->call($scope, $never, sub { push @events, $_[0]; Future->done })->get;
    is $events[0]{status}, 400, 'reject a malformed examined hop';
}
my $real = {type => 'http', client => $peer, headers => [['X-Real-IP', $outside]]};
is forwarded($rules, $real), exact_ref($real), 'X-Real-IP alone has no effect';
ok !exists $real->{'pagi.original_client'};


for my $type (qw(http sse websocket)) {
    for my $field ('http', " \tHTTPS\t") {
        my $scope = {
            type => $type, scheme => 'http', client => $peer, server => ['internal', 80],
            path => '/a', raw_path => '/%61', root_path => '', query_string => 'q=1',
            headers => [[$proto, $field]], state => {}, 'pagi.connection' => {}, 'pagi.transport' => {},
        };
        my $seen = forwarded($rules, $scope);
        my $expected = $field eq 'http' ? 'http' : 'https';
        $expected =~ s/^http/ws/ if $type eq 'websocket';
        is $seen->{scheme}, $expected, "$type maps $field to $expected";
        is $scope->{scheme}, 'http', 'original scheme';
        is $scope->{headers}, [[$proto, $field]], 'does not trim input in place';
        for my $key (qw(headers server client state pagi.connection pagi.transport)) {
            is $seen->{$key}, exact_ref($scope->{$key}), "preserves $key";
        }
        ok !exists $seen->{'pagi.original_client'}, 'scheme alone leaves the client alone';
    }
}
for my $fields (['https','https'], ['http, https'], [''], [" \t"], ['wss'], ['ftp'],
                ["http\xDF"], ["\x85https"], ["https\xA0"], ["https\xC3\xA0"], ["http\xC9"]) {
    my $scope = {type => 'http', client => $peer, headers => [map { [$proto, $_] } @$fields]};
    my @events;
    $class->new(trusted_proxies => $rules, app => $never)
        ->call($scope, $never, sub { push @events, $_[0]; Future->done })->get;
    is $events[0]{status}, 400, 'only one http or https scheme';
}

done_testing;

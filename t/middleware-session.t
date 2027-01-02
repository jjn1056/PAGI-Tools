use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use Future;
use PAGI::Session;
use PAGI::Middleware::Session;
use PAGI::Middleware::Session::State::Cookie;
use PAGI::Middleware::Session::State::Header;
use PAGI::Middleware::Session::Store::Memory;
use PAGI::Response::Text;
use PAGI::Test::Client;

my $class = 'PAGI::Middleware::Session';
my $memory = 'PAGI::Middleware::Session::Store::Memory';
my $header = 'PAGI::Middleware::Session::State::Header';
my $cookie = 'PAGI::Middleware::Session::State::Cookie';
my $now = 1_000;
{
    package Local::Clock;
    use parent -norequire, 'PAGI::Middleware::Session';
    sub _now { $now }
}

is warns { $class->new(store => $memory->new) }, 0;
like warnings { $class->new; $class->new }, [qr/memory.*worker/i], 'implicit default warns once';
isnt $class->new->store, exact_ref($class->new->store);
like dies { $class->new(store => undef) }, qr/store/;
like dies { $class->new(expire => 0) }, qr/expire/;
like dies { $class->new(stroe => $memory->new) }, qr/stroe/, 'a typo cannot select the default store';
for my $misplaced (qw(cookie_options cookie_name secret)) {
    like dies { $class->new($misplaced => 'value') }, qr/$misplaced/, "reject misplaced $misplaced";
}
like dies { $cookie->new(secure => 1) }, qr/secure/, 'cookie flags belong in cookie_options';
like dies { $header->new(header_name => 'X-ID', pattern => qr/token/) }, qr/pattern/;
like dies { $header->new(header_name => "bad\nname") }, qr/header_name/;

my $base = [['vary','Origin'], ['set-cookie','theme=dark']];
my $handler = sub {
    my ($scope, $receive, $send) = @_;
    my $s = PAGI::Session->from($scope);
    my $path = $scope->{path};
    $s->set(cart => ['pen']) if $path eq '/new';
    push @{$s->get('cart')}, 'book' if $path eq '/add';
    $s->regenerate if $path eq '/rotate';
    $s->destroy if $path eq '/logout';
    $s->set(cart => []) if $path eq '/error';
    if ($path eq '/abort') {
        push @{$s->get('cart')}, 'failed';
        return Future->fail("aborted\n");
    }
    return PAGI::Response::Text->new(
        content => join(',', @{$s->get('cart', ['guest'])}),
        status => $path eq '/error' ? 500 : 200,
        headers => $base,
    )->call(@_);
};

for my $mode (qw(cookie header)) {
    subtest "$mode lifecycle" => sub {
        my $cookies = $mode eq 'cookie';
        my $state = $cookies ? $cookie->new(cookie_name => 'sid', cookie_options => {
            path => '/app', secure => 1, domain => 'example.org',
        }) : $header->new(header_name => 'X-Cart-ID');
        my $mw = $class->new(store => $memory->new, state => $state);
        my $c = PAGI::Test::Client->new(app => $mw->wrap($handler), raise_app_exceptions => 1);
        my $value = sub {
            my ($res) = @_;
            return $res->header('X-Cart-ID') unless $cookies;
            my ($field) = grep { /^sid=/ } @{$res->header_all('set-cookie')};
            return undef unless defined $field;
            return (split /;/, substr($field,4))[0] // '';
        };
        my $request = sub {
            my ($path, $id) = @_;
            $c->clear_cookies;
            my @headers = !defined $id ? () : $cookies ? (['cookie',"sid=$id"]) : (['X-Cart-ID',$id]);
            return $c->get($path, headers => \@headers);
        };
        my $guest = $request->('/');
        is $value->($guest), undef, 'untouched guest';
        is lc($guest->header('vary')), $cookies ? 'origin, cookie' : 'origin, x-cart-id';
        my $new = $request->('/new', 'unrecognized');
        my $id = $value->($new);
        like $id, qr/^[a-f0-9]{64}$/, 'new server-assigned ID';
        is $new->header('cache-control'), 'no-store';
        is $new->header_all('set-cookie')->[0], 'theme=dark';
        if ($cookies) {
            like $new->header_all('set-cookie')->[1], qr/Path=\/app; Domain=example.org; SameSite=Lax; Secure; HttpOnly/;
        } else {
            is $c->get('/', headers => [['x-cart-id',$id],['X-Cart-ID',$id]])->text, 'guest';
        }
        my $same = $request->('/', $id);
        is $same->text, 'pen';
        is $value->($same), undef, 'no change';
        $request->('/add', $id);
        is $request->('/', $id)->text, 'pen,book', 'nested edit saved';
        like dies { $request->('/abort', $id) }, qr/aborted/;
        is $request->('/error', $id)->status, 500;
        is $request->('/', $id)->text, 'pen,book', 'neither failure persisted';
        my $next = $value->($request->('/rotate', $id));
        ok defined $next && $next ne $id;
        is $request->('/', $id)->text, 'guest', 'old ID revoked';
        is $request->('/', $next)->text, 'pen,book';
        my $out = $request->('/logout', $next);
        is $value->($out), '', 'explicit clearing';
        like $out->header_all('set-cookie')->[1], qr/Path=\/app; Domain=example.org; .*Max-Age=0/ if $cookies;
        is $request->('/', $next)->text, 'guest';
        is $base, [['vary','Origin'], ['set-cookie','theme=dark']];
    };
}

subtest 'refresh and expiry' => sub {
    $now = time;
    my $mw = Local::Clock->new(store => $memory->new, expire => 10);
    my $c = PAGI::Test::Client->new(app => $mw->wrap($handler));
    $c->get('/new');
    $now += 6;
    like $c->get('/')->header_all('set-cookie')->[1], qr/^pagi_session=/;
    $now += 6;
    is $c->get('/')->text, 'pen';
    $now += 11;
    is $c->get('/')->text, 'guest';
};

subtest 'stream snapshots and scope ownership' => sub {
    my $store = $memory->new;
    $store->set('one', {_id=>'one', _last_access=>time, cart=>['pen']})->get;
    my $mw = $class->new(store => $store);
    my $app = $mw->wrap(sub {
        my $s = PAGI::Session->from($_[0]);
        is $s->get('cart'), ['pen'];
        like dies { $s->set(name => 'X') }, qr/read-only/;
        like dies { $s->regenerate }, qr/read-only/;
        like dies { $s->destroy }, qr/read-only/;
        push @{$s->get('cart')}, 'local';
        return Future->done;
    });
    for my $type (qw(websocket sse)) {
        my $scope = {type=>$type, headers=>[['cookie','pagi_session=one']]};
        $app->($scope, undef, undef)->get;
        ok !exists $scope->{'pagi.session'};
    }
    is $store->get('one')->get->{cart}, ['pen'];
    my $seen;
    my $pass = $class->new(store=>$store)->wrap(sub { $seen = shift; Future->done });
    for my $scope ({type=>'lifespan'}, {type=>'other'}, {type=>'http', 'pagi.session'=>{}}) {
        $pass->($scope, undef, undef)->get;
        is $seen, exact_ref($scope);
    }
};

{
    package Local::Delayed;
    sub get { $_[0]{read} }
    sub set { $_[0]{record} = $_[2]; $_[0]{write} }
    sub delete { $_[0]{remove} }
}
subtest 'storage settles before dispatch and before response start' => sub {
    my $store = bless {}, 'Local::Delayed';
    my ($session, @events);
    my $app = $class->new(store=>$store)->wrap(sub {
        my ($scope, undef, $send) = @_;
        $session = PAGI::Session->from($scope);
        $session->set(name => 'new');
        return $send->({type=>'http.response.start', status=>303, headers=>[]});
    });
    for my $fail (0, 1) {
        $store->{read} = Future->new;
        $store->{write} = Future->new;
        @events = ();
        $session = undef;
        my $f = $app->({type=>'http', headers=>[['cookie','pagi_session=x']]},
            undef, sub { push @events, shift; return Future->done });
        is $session, undef;
        $store->{read}->done(undef);
        is $session->get('name'), 'new';
        like dies { $session->delete('name') }, qr/read-only/;
        is \@events, [];
        if ($fail) {
            $store->{write}->fail("offline\n");
            like dies { $f->get }, qr/offline/;
            is \@events, [];
        } else {
            $store->{write}->done('opaque');
            $f->get;
            is scalar @events, 1;
            like $events[0]{headers}[-1][1], qr/pagi_session=opaque/;
        }
    }
};
subtest 'rotation snapshots nested values before awaiting deletion' => sub {
    my $store = bless {
        read => Future->done({_id=>'old', _last_access=>time, cart=>['pen']}),
        remove => Future->new, write => Future->done('new'),
    }, 'Local::Delayed';
    my $cart;
    my $app = $class->new(store => $store)->wrap(sub {
        my ($scope, undef, $send) = @_;
        my $s = PAGI::Session->from($scope);
        $cart = $s->get('cart');
        $s->regenerate;
        return $send->({type=>'http.response.start', status=>200});
    });
    my $f = $app->({type=>'http',headers=>[['cookie','pagi_session=old']]}, undef, sub { Future->done });
    ok !$f->is_ready;
    push @$cart, 'too late';
    $store->{remove}->done(1);
    $f->get;
    is $store->{record}{cart}, ['pen'], 'saved the value as it was at start';
};

subtest 'a late rotation cannot restore a session after logout' => sub {
    my $store = $memory->new;
    $store->set('one', {_id=>'one', _last_access=>time, user_id=>17})->get;
    my $go = Future->new;
    my $app = $class->new(store=>$store)->wrap(async sub {
        my ($scope, undef, $send) = @_;
        my $s = PAGI::Session->from($scope);
        if ($scope->{path} eq '/rotate') {
            $s->regenerate;
            await $go;
        } else {
            $s->destroy;
        }
        await $send->({type=>'http.response.start',status=>200});
    });
    my $scope = {type=>'http',headers=>[['cookie','pagi_session=one']]};
    my @late;
    my $pending = $app->({%$scope, path=>'/rotate'}, undef,
        sub { push @late, shift; Future->done });
    $app->({%$scope, path=>'/logout'}, undef, sub { Future->done })->get;
    $go->done;
    like dies { $pending->get }, qr/no longer exists/;
    is scalar @late, 0, 'no replacement issued';
    is $store->get('one')->get, undef;
};

done_testing;

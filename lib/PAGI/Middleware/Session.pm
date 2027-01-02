package PAGI::Middleware::Session;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Crypt::URandom ();
use Future::AsyncAwait;
use JSON::MaybeXS ();
use Scalar::Util ();
use PAGI::Middleware::Session::State::Cookie ();
use PAGI::Middleware::Session::Store::Memory ();
use PAGI::Utils ();
use Class::Tiny qw(store), {
    expire => 3600,
    state  => sub { PAGI::Middleware::Session::State::Cookie->new },
};

my $warned;
my $json = JSON::MaybeXS->new(canonical => 1);

sub BUILD {
    my ($self, $args) = @_;
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("Session has unknown option '$name'") unless $known{$name};
    }
    Carp::croak('expire must be a positive number of seconds')
        unless defined $self->expire && $self->expire =~ /\A[0-9]+\z/ && $self->expire > 0;
    my $state = $self->state;
    Carp::croak('state must implement extract, inject and clear')
        unless Scalar::Util::blessed($state) && $state->can('extract')
            && $state->can('inject') && $state->can('clear');
    if (exists $args->{store}) {
        my $store = $self->store;
        Carp::croak('store must implement get, set and delete')
            unless Scalar::Util::blessed($store) && $store->can('get')
                && $store->can('set') && $store->can('delete');
    } else {
        $self->store(PAGI::Middleware::Session::Store::Memory->new);
        warn "Session uses process memory by default. Data is lost on restart and not shared between workers.\n"
            unless $warned++;
    }
}

sub _now { time }

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $type = $scope->{type} // '';
    return await $self->app->($scope, $receive, $send)
        if exists $scope->{'pagi.session'}
        || ($type ne 'http' && $type ne 'sse' && $type ne 'websocket');

    my $value = $self->state->extract($scope);
    my $data;
    if (defined $value && length $value) {
        $data = await $self->store->get($value);
        if (defined $data) {
            my $last = $data->{_last_access} // $data->{_created} // 0;
            $data = undef if $self->_now - $last >= $self->expire;
        }
    }
    $data //= {};
    my $id = $data->{_id};
    my $inner = { %$scope, 'pagi.session' => $data };
    $inner->{'pagi.session_id'} = $id if defined $id;
    if ($type ne 'http') {
        $data->{_read_only} = 1;
        return await $self->app->($inner, $receive, $send);
    }

    # Compare the whole record so edits inside a cart or other nested
    # value count even when the handler never called set.
    my $before = $json->encode($data);
    my $wrapped = async sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start') {
            my @headers = @{$event->{headers} // []};
            my $state = $self->state;
            PAGI::Utils::merge_vary(\@headers, $state->can('vary') ? $state->vary : '*');
            $data->{_read_only} = 1;
            if ($event->{status} < 500) {
                await $self->_commit($data, $id, $before, \@headers);
            }
            $event = { %$event, headers => \@headers };
        }
        await $send->($event);
    };
    await $self->app->($inner, $receive, $wrapped);
}

async sub _commit {
    my ($self, $data, $id, $before, $headers) = @_;
    my $store = $self->store;
    if ($data->{_destroyed}) {
        await $store->delete($id) if defined $id;
        push @$headers, ['cache-control', 'no-store'];
        $self->state->clear($headers);
        return;
    }
    my $now = $self->_now;
    my %record = %$data;
    delete $record{_read_only};
    my $rotate = delete $record{_regenerated};
    my $last = $record{_last_access} // $record{_created} // $now;
    my $refresh = defined $id && ($now - $last) * 2 > $self->expire;
    my $snapshot = $json->encode(\%record);
    return unless $rotate || $refresh || $snapshot ne $before;

    # Detach nested values before the first store operation can suspend.
    my $saved = $json->decode($snapshot);
    if ($rotate || !defined $id) {
        if (defined $id) {
            my $removed = await $store->delete($id);
            die "Session no longer exists\n" unless $removed;
        }
        $id = unpack('H*', Crypt::URandom::urandom(32));
        $data->{_id} = $saved->{_id} = $id;
        $saved->{_created} = $now;
    }
    $saved->{_last_access} = $now;
    $saved->{_expires} = $now + $self->expire;
    my $value = await $store->set($id, $saved);
    Carp::croak('Session store returned an empty transport value')
        unless defined $value && !ref $value && length $value;
    push @$headers, ['cache-control', 'no-store'];
    $self->state->inject($headers, $value, {});
}

1;

__END__

=head1 NAME

PAGI::Middleware::Session - Load a visitor's session and save it before sending HTTP headers

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::Session;
    use PAGI::Middleware::Session::Store::Memory;
    use PAGI::Utils qw(with_middleware);

    sub application ($routes, $authentication) {
        my $store = PAGI::Middleware::Session::Store::Memory->new;
        return with_middleware(
            $routes,
            PAGI::Middleware::Session->new(store => $store),
            $authentication,
        );
    }

    # In the authentication backend
    use PAGI::Session;

    sub user_id ($conn) {
        return PAGI::Session->from($conn)->get('user_id', undef);
    }

=head1 CONFIGURATION

=head2 store

By default each middleware instance creates its own
L<PAGI::Middleware::Session::Store::Memory> and warns once per process.
Choosing Memory explicitly is silent. For multiple workers, supply a shared
store implementing L<PAGI::Middleware::Session::Store>, or use the separate
PAGI-Middleware-Session-Store-Cookie distribution. That store keeps the
encrypted record on the client. All workers need the same secret and an
outstanding copy can still be used after logout until it expires.

=head2 state

The state object reads the incoming value and writes its replacement.
L<PAGI::Middleware::Session::State::Cookie> is the default. Configure
C<cookie_options> on the state, including C<< secure => 1 >> for HTTPS.
For a client that manages a dedicated header, use:

    use PAGI::Middleware::Session::State::Header;

    my $state = PAGI::Middleware::Session::State::Header->new(
        header_name => 'X-Session-ID',
    );

    my $sessions = PAGI::Middleware::Session->new(state => $state);

A custom state implements C<extract($scope)>, C<inject($headers, $value, {})>
and C<clear($headers)>. A missing value is undef. Write lowercase field
names to the supplied array of pairs. Return the request field name from
C<vary> for cache selection. Without it, the middleware uses C<Vary: *>.
Responses issuing or clearing a session value include C<Cache-Control: no-store>.

=head2 expire

Record lifetime in seconds, default 3600. Changed sessions refresh at
response start. A read refreshes once more than half the interval has
elapsed since the last save. An expired or unknown value starts a fresh
empty session. The first save creates a random ID. Untouched guests get
no cookie or header.

=head1 LIFECYCLE

Install Session before middleware that reads L<PAGI::Session>. It adds
C<pagi.session> to a shallow copy of the scope. For an existing session,
C<pagi.session_id> holds the incoming record's ID. An outer session takes
precedence. Lifespan and other unrecognized scopes pass through unchanged.

HTTP handlers can change the record until C<http.response.start>. The
middleware awaits storage before forwarding that event. This includes
redirects. No changes are saved on a 5xx response or if the app fails
before start. Store failures propagate. A network failure after saving
cannot undo the write. WebSockets and SSE read one snapshot on entry
and never save or refresh it.

Call C<regenerate> at login and C<destroy> at logout. Treat session
values as credentials. Use HTTPS and protect state-changing browser
requests against CSRF. This middleware does not authenticate users.

=cut

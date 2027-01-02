package PAGI::Session;

use v5.24;
use warnings;
use Carp ();

sub from {
    my ($class, $source) = @_;
    my $scope = ref($source) eq 'HASH' ? $source : $source->scope;
    my $data = $scope->{'pagi.session'};
    Carp::croak('Missing pagi.session. Install Session middleware first')
        unless ref($data) eq 'HASH';
    return bless { data => $data }, $class;
}

sub id { $_[0]{data}{_id} }

sub _key {
    Carp::croak('Session keys starting with _ are reserved') if $_[0] =~ /^_/;
    return $_[0];
}

sub get {
    my ($self, $key, $default) = @_;
    Carp::croak('get expects a key and optional default') unless @_ == 2 || @_ == 3;
    return $self->{data}{$key} if exists $self->{data}{_key($key)};
    return $default if @_ == 3;
    Carp::croak("Session key '$key' does not exist");
}

sub exists { exists $_[0]{data}{_key($_[1])} }

sub _writable {
    my $data = $_[0]{data};
    Carp::croak('Session is read-only') if $data->{_read_only};
    Carp::croak('Session has been destroyed') if $data->{_destroyed};
    return $data;
}

sub set {
    my $self = shift;
    Carp::croak('set expects key/value pairs') if @_ % 2;
    my $data = $self->_writable;
    my %pairs = @_;
    _key($_) for keys %pairs;
    @$data{keys %pairs} = values %pairs;
    return $self;
}

sub delete {
    my ($self, @keys) = @_;
    my $data = $self->_writable;
    _key($_) for @keys;
    delete @$data{@keys};
    return $self;
}

sub regenerate {
    my ($self) = @_;
    $self->_writable->{_regenerated} = 1;
    return $self;
}

sub destroy {
    my ($self) = @_;
    my $data = $self->_writable;
    %$data = (_destroyed => 1);
    return $self;
}

sub keys { grep { !/^_/ } keys %{$_[0]{data}} }

1;

__END__

=head1 NAME

PAGI::Session - Access one visitor's session

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Session;

    sub visit ($req) {
        my $session = PAGI::Session->from($req);
        $session->set(visits => $session->get('visits', 0) + 1);
        return $session->get('visits');
    }

=head1 METHODS

=head2 from($source)

Read the record installed by L<PAGI::Middleware::Session> on a scope,
request, HTTP connection, WebSocket or SSE stream. Missing middleware
raises an error. All views of the same request share the same data.

=head2 get($key), get($key, $default), exists($key), keys

A missing key raises an error unless you give a default. A stored undef
counts as present. C<keys> lists application keys. Names beginning with
an underscore belong to the middleware.

=head2 set(%pairs), delete(@keys)

Set or remove one or more fields and return the session. Use values
that can round-trip through JSON. Changes to nested data before response
start count too. The helper refuses writes on WebSockets, SSE and after
HTTP response start. Changing a reference then cannot update the store.

=head2 id

The current session ID, undef before the first save. Keep it private.

=head2 regenerate

Request a new ID at response start, retaining the data. Call this when
a user logs in or changes privilege. The application verifies the login.

=head2 destroy

Discard this request's data immediately and schedule deletion and
client-side clearing at response start. Further writes raise an error.
A self-contained cookie store cannot revoke an outstanding copy.

=cut

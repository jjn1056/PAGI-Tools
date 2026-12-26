package PAGI::State;

use v5.24;
use warnings;
use Carp ();
use Scalar::Util ();

sub new {
    my ($class, $kind, $input) = @_;
    Carp::croak('Pass either scope => $scope or source => $object')
        unless @_ == 3 && defined $kind && ($kind eq 'scope' || $kind eq 'source');

    my $scope = $input;
    if ($kind eq 'source') {
        Carp::croak('source must be an object with a scope method')
            unless Scalar::Util::blessed($input) && $input->can('scope');
        $scope = $input->scope;
    }
    Carp::croak('scope must be a hash reference') unless ref $scope eq 'HASH';
    my $data = $scope->{state};
    Carp::croak('scope state must be a hash reference')
        if exists $scope->{state} && ref $data ne 'HASH';

    tie my %view, 'PAGI::State::_ReadOnly', $data;
    return bless \%view, $class;
}

sub get {
    my ($self, $key, $default) = @_;
    Carp::croak('get expects a key and an optional default') unless @_ == 2 || @_ == 3;
    return $self->{$key} if exists $self->{$key};
    return $default if @_ == 3;

    my $view = tied %$self;
    Carp::croak("State key '$key' does not exist: this scope has no application state (did lifespan startup run?)")
        unless $view->{supplied};
    my @available = sort keys %{ $view->{data} };
    Carp::croak("State key '$key' does not exist. Available keys: "
        . (@available ? join(', ', @available) : '(none)'));
}

sub exists {
    my ($self, $key) = @_;
    return exists $self->{$key};
}

sub get_many {
    my ($self, @keys) = @_;
    return map { scalar $self->get($_) } @keys;
}

{
    package PAGI::State::_ReadOnly;

    sub TIEHASH {
        my ($class, $data) = @_;
        return bless { data => $data // {}, supplied => defined $data }, $class;
    }
    sub FETCH   { return $_[0]{data}{$_[1]} }
    sub EXISTS  { return exists $_[0]{data}{$_[1]} }
    sub SCALAR  { return scalar keys %{ $_[0]{data} } }

    sub FIRSTKEY {
        my ($self) = @_;
        $self->{remaining} = [keys %{ $self->{data} }];
        return pop @{ $self->{remaining} };
    }
    sub NEXTKEY { return pop @{ $_[0]{remaining} } }

    sub STORE  { Carp::croak('Application state is read-only') }
    sub DELETE { goto &STORE }
    sub CLEAR  { goto &STORE }
}

1;

__END__

=head1 NAME

PAGI::State - Read application state from a PAGI scope

=head1 SYNOPSIS

    my $state = $conn->state;
    my ($pool, $queue) = $state->get_many(qw(db queue));
    my $region = $state->get('region', 'local');

=head1 DESCRIPTION

The main reason to use C<PAGI::State> is to catch typos in state keys.
If startup registered C<queue>, a handler that reads C<< $state->{qeue} >>
silently gets C<undef>. Calling C<< $state->get('qeue') >> raises an error
at the lookup and lists the available keys, including C<queue>.

Lifespan startup puts shared resources in C<< $scope->{state} >>. Each
request receives a shallow copy of that hash. C<PAGI::State> lets a
handler use those resources and keeps the top-level keys read-only.
For example, a handler can push a job onto a shared queue. Assigning a
new queue to C<< $state->{queue} >> raises an error.

Ordinary Perl hash reads work, including C<exists>, C<keys> and slices.

To share values that a handler writes during a single request or stream,
see L<PAGI::Stash>.

=head1 METHODS

=head2 new

    my $state = PAGI::State->new(scope  => $scope);
    my $state = PAGI::State->new(source => $request);

Supply either the PAGI scope hashref or an object whose C<scope> method
returns it. Both forms read the same underlying state hash. A scope that
omits C<state> yields an empty reader.

=head2 get

    my $pool = $state->get('db');
    my $region = $state->get('region', 'local');

A required lookup raises an error naming the missing key and listing the
available keys. If the scope omitted state entirely, the error points to
lifespan startup. A supplied default applies only when the key is absent.
A stored C<undef> or zero is returned as supplied.

=head2 get_many

    my ($pool, $queue) = $state->get_many(qw(db queue));

Returns a list of required values in the order requested. The first
missing key raises the same error as C<get>.

=head2 exists

    my $has_queue = $state->exists('queue');

True when the key is present, including when its value is C<undef>.

=cut

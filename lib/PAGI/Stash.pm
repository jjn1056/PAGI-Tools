package PAGI::Stash;

use v5.24;
use warnings;
use Carp ();
use Exporter 'import';

our @EXPORT_OK = qw(stash);

sub stash { return __PACKAGE__->new(@_) }

sub new {
    my ($class, $source) = @_;
    my $scope = ref($source) eq 'HASH' ? $source : $source->scope;
    my $data = $scope->{'pagi.stash'};
    Carp::croak('No stash in this scope. Put PAGI::Middleware::Stash above every layer that uses it')
        unless ref($data) eq 'HASH';
    return bless { data => $data }, $class;
}

sub get {
    my ($self, $key, $default) = @_;
    my $data = $self->{data};
    return $data->{$key} if exists $data->{$key};
    return $default if @_ == 3;

    my @available = sort keys %$data;
    Carp::croak("Stash key '$key' does not exist. Available keys: "
        . (@available ? join(', ', @available) : '(none)'));
}

sub get_many {
    my ($self, @keys) = @_;
    return map { scalar $self->get($_) } @keys;
}

sub exists {
    my ($self, $key) = @_;
    return exists $self->{data}{$key};
}

sub set {
    my ($self, %values) = @_;
    $self->{data}{$_} = $values{$_} for keys %values;
    return $self;
}

sub delete {
    my ($self, @keys) = @_;
    delete @{$self->{data}}{@keys};
    return $self;
}

1;

__END__

=head1 NAME

PAGI::Stash - Share values between middleware and a handler for one request

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Stash qw(stash);

    # In a handler, after finding the order
    stash($req)->set(order_id => $order->id);

    # In logging middleware, after the handler returns
    my $id = stash($scope)->get('order_id', '-');

=head1 DESCRIPTION

Put L<PAGI::Middleware::Stash> outside both the logger and the handler.
They then share a hash, even when a router hands the handler a copy of
the scope. Each HTTP request, WebSocket connection or SSE stream gets
its own stash.

Use L<PAGI::State> to read resources set up at application startup.
For example, a handler might read a database pool from state and write
the order ID it found to the stash.

=head1 FUNCTIONS

=head2 stash

    my $stash = stash($scope);
    my $stash = stash($req);

Import C<stash> explicitly. It accepts a scope hashref or any object with a
C<scope> method, including a request, WebSocket or SSE stream.
C<< PAGI::Stash->new($scope) >> and C<< PAGI::Stash->new($req) >> do the
same thing without an import.

A framework can supply its own plain hashref in C<< $scope->{'pagi.stash'} >>.
If the hash is missing, the lookup dies. Creating it in the handler would
leave the logger looking at a scope without it.

=head1 METHODS

=head2 set

    $stash->set(order_id => 42, paid => 0);

Store one or more key/value pairs. Returns the stash.

=head2 get

    my $id = $stash->get('order_id');
    my $discount = $stash->get('discount', 0);

A typo such as C<order_di> raises an error listing the available keys.
A default applies only to a missing key. A stored C<undef> or zero wins.

=head2 get_many

    my ($id, $paid) = $stash->get_many(qw(order_id paid));

Read required values in order. A missing key raises the same error as C<get>.

=head2 exists

    my $known = $stash->exists('discount');

True even when the stored value is C<undef>.

=head2 delete

    $stash->delete('order_id', 'paid');

Remove the named keys for all readers. Returns the stash.

=cut

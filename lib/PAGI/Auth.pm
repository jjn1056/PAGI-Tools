package PAGI::Auth;

use v5.24;
use warnings;
use Carp ();
use Scalar::Util ();

sub authenticated { my $class = shift; return $class->new(@_, is_authenticated => 1) }
sub anonymous     { my $class = shift; return $class->new(@_, is_authenticated => 0) }

sub new {
    my $class = shift;
    Carp::croak('Authentication options must be name/value pairs') if @_ % 2;
    my %args = @_;
    my $flag = $args{is_authenticated};
    Carp::croak('is_authenticated must be 0 or 1')
        unless defined $flag && !ref($flag) && ($flag eq '0' || $flag eq '1');
    Carp::croak('An authenticated result requires a user') if $flag && !defined $args{user};
    Carp::croak('Only an anonymous result can have a failure') if $flag && defined $args{failure};
    Carp::croak('Only an authenticated result can have credentials')
        if !$flag && defined $args{credentials};

    my $scopes = exists $args{scopes} ? $args{scopes} : [];
    Carp::croak('scopes must be an arrayref of defined strings')
        unless ref($scopes) eq 'ARRAY' && !grep { !defined || ref } @$scopes;
    return bless { %args, scopes => [@$scopes] }, $class;
}

sub from {
    my ($class, $source) = @_;
    my $scope = ref($source) eq 'HASH' ? $source : $source->scope;
    my $result = $scope->{'pagi.auth'};
    Carp::croak('Expected a PAGI::Auth result in scope. Is PAGI::Middleware::Authentication installed?')
        unless Scalar::Util::blessed($result) && $result->isa(__PACKAGE__);
    return $result;
}

sub is_authenticated { $_[0]{is_authenticated} }
sub user             { $_[0]{user} }
sub credentials      { $_[0]{credentials} }
sub failure          { $_[0]{failure} }
sub scopes           { [@{ $_[0]{scopes} }] }

sub has_scope {
    my ($self, $name) = @_;
    Carp::croak('has_scope requires one scope name') unless @_ == 2 && defined $name && !ref $name;
    for my $grant (@{ $self->{scopes} }) {
        return 1 if $grant eq $name;
    }
    return 0;
}

sub has_all_scopes {
    my $self = shift;
    for my $name (@_) {
        return 0 unless $self->has_scope($name);
    }
    return 1;
}

sub has_any_scope {
    my $self = shift;
    for my $name (@_) {
        return 1 if $self->has_scope($name);
    }
    return 0;
}

1;

__END__

=head1 NAME

PAGI::Auth - Identity and grants for one request or connection

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Auth;

    sub identify ($user, $grants) {
        return PAGI::Auth->anonymous unless defined $user;
        return PAGI::Auth->authenticated(user => $user, scopes => $grants);
    }

    sub can_publish ($req) {
        my $auth = PAGI::Auth->from($req);
        return $auth->is_authenticated
            && $auth->has_all_scopes('notes:read', 'notes:write');
    }

=head1 DESCRIPTION

In normal use you never call C<new> directly. The backend returns a result
using C<authenticated> or C<anonymous>. L<PAGI::Middleware::Authentication>
puts it in the scope and the application retrieves it with C<from>.

=head1 METHODS

=head2 authenticated(user => $user, scopes => \@names, credentials => $data)

The backend has verified the caller. Supply any defined user, including
an ID of C<0>. Scopes and credentials are optional. Two tokens for the same
user can carry different grants. No grant is implicit.

=head2 anonymous(user => $guest, scopes => \@names, failure => $reason)

All arguments are optional. A guest can have public grants and can implement
the same methods as a member. An application can supply a failure reason
when a credential was rejected and omit it when none was presented.

=head2 from($source)

Return the same result installed under C<pagi.auth>. Pass a scope hashref,
request, HTTP connection, WebSocket or SSE stream. A missing or invalid
result raises a configuration error. This never runs the backend.

=head2 is_authenticated

The explicit authentication decision. Check this when identity matters,
even when a guest has a user object or scopes.

=head2 user

The application value, or C<undef> for an anonymous result without a guest.

=head2 scopes

A fresh arrayref of the granted names in order, empty by default.
Changing either the original list or the returned list leaves the grants
unchanged.

=head2 has_scope($name)

Test one name for exact, case-sensitive membership.

=head2 has_all_scopes(@names)

True if every name is present. True with no arguments.

=head2 has_any_scope(@names)

True if at least one name is present. False with no arguments.

=head2 credentials

Application data for an accepted credential, such as a token record or
verified JWT claims. Defaults to C<undef>. The backend chooses what to keep.

=head2 failure

Application data describing rejection, or C<undef>. Check with C<defined>
when a reason can be false. The application decides what to tell clients.
User, credential and failure references are retained as supplied.

=head2 new(is_authenticated => $flag, ...)

For explicit initialization or subclass customization. The flag must be
C<0> or C<1>. Both named constructors invoke this method with their own
flag. An authenticated result requires a defined user and cannot carry a
defined failure. An anonymous result cannot carry defined credentials.

=cut

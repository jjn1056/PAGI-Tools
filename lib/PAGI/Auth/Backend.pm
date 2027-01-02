package PAGI::Auth::Backend;

use v5.24;
use warnings;
use Carp ();

sub from_code {
    my ($class, $code) = @_;
    Carp::croak('from_code requires one code reference') unless @_ == 2 && ref($code) eq 'CODE';
    return bless { code => $code }, $class;
}

sub authenticate {
    my ($self, $conn) = @_;
    return $self->{code}->($conn);
}

1;

__END__

=head1 NAME

PAGI::Auth::Backend - Adapt a callback to the authentication backend interface

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Auth;
    use PAGI::Auth::Backend;
    use PAGI::Middleware::Authentication;

    sub application ($app, $store) {
        my $backend = PAGI::Auth::Backend->from_code(async sub ($conn) {
            my $field = $conn->headers->authorization('Bearer');
            return PAGI::Auth->anonymous(failure => 'invalid_request')
                if $field->is_malformed;
            return PAGI::Auth->anonymous unless $field->has_credentials;
            my $row = await $store->find($field->token);
            return PAGI::Auth->anonymous(failure => 'invalid_token')
                unless defined $row;
            return PAGI::Auth->authenticated(
                user => $row->{user}, scopes => $row->{scopes},
            );
        });
        return PAGI::Middleware::Authentication->new(backend => $backend)->wrap($app);
    }

=head1 BACKEND INTERFACE

Any object with an C<authenticate($conn)> method can serve as a backend
for L<PAGI::Middleware::Authentication>. No inheritance is required.
The middleware calls the method in scalar context with one
L<PAGI::HTTPConnection>. Return one L<PAGI::Auth> result directly or
a Future that completes with one result.

Return an anonymous result when the caller presents no credentials.
For a rejected credential, the result can include a failure reason.
Let operational errors such as a failed lookup propagate.

=head1 METHODS

=head2 from_code($callback)

Build a backend around one code reference. Pass the object to the
middleware once when assembling the application.

=head2 authenticate($conn)

Call the wrapped callback with just the connection. The adapter returns
the original result or Future and lets exceptions propagate. The
middleware awaits the result and checks its type.

=cut

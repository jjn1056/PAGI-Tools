package PAGI::Middleware::Role::BadRequest;

use v5.24;
use warnings;
use Role::Tiny;
use PAGI::Response::Text ();

requires 'refuse';

sub bad_request {
    my ($self, $scope, $reason) = @_;
    if (my $refuse = $self->refuse) {
        my $response = $refuse->($scope, $reason);
        return $response if defined $response;
    }
    return PAGI::Response::Text->new(status => 400, content => 'Bad Request');
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::Role::BadRequest - Choose a response for a refused request

=head1 DESCRIPTION

The consuming middleware supplies a C<refuse> accessor and calls
C<bad_request($scope, $reason)> before sending a response. The role makes
one synchronous call to the optional code reference in scalar context.
Return a L<PAGI::Response> or C<undef> for the default plain text 400
C<Bad Request>. Omitting the callback also selects the default.

    use v5.40;
    use PAGI::Response::JSON;

    my $refuse = sub ($scope, $reason) {
        return PAGI::Response::JSON->new(
            status => 400, content => { error => $reason },
        );
    };

The scope is the one the middleware received. It can contain the rejected
input. Each middleware documents its reason strings. A callback exception
propagates to the caller. A subclass may override C<bad_request> and use
C<SUPER::bad_request> to delegate to this policy.

=cut

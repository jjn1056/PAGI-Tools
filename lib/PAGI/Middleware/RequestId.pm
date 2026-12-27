package PAGI::Middleware::RequestId;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use constant _DEFAULT_HEADER => 'x-request-id';

sub header {
    return _set_header($_[0], @_ == 2 ? $_[1] : _DEFAULT_HEADER) if @_ > 1;
    return exists $_[0]{header} ? $_[0]{header} : _DEFAULT_HEADER;
}

use Class::Tiny {
    header         => _DEFAULT_HEADER,
    trust_incoming => 0,
    generator      => sub { \&_generate_id },
};
use Crypt::URandom ();
use Future::AsyncAwait;
use PAGI::Headers ();

sub _set_header {
    my ($self, $name) = @_;
    # An overridden getter can choose a different field for every request.
    $self->{_header_key} = defined $name && !ref $name && $self->can('header') == \&header
        ? $name =~ tr/A-Z/a-z/r : undef;
    return $self->{header} = $name;
}

sub BUILD {
    my ($self) = @_;
    _set_header($self, $self->header) if $self->can('header') == \&header;
}

my $counter = 0;
sub _generate_id {
    $counter = ($counter + 1) & 0xffff;
    return sprintf '%08x-%04x-%04x-%s', time, $$ & 0xffff, $counter,
        unpack('H*', Crypt::URandom::urandom(6));
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    return await $self->app->($scope, $receive, $send) unless $scope->{type} eq 'http';

    my $name = $self->{_header_key} // ($self->header =~ tr/A-Z/a-z/r);
    my $id = $self->trust_incoming
        ? PAGI::Headers->_get_single_from($scope->{headers}, $name) : undef;
    $id //= $self->generator->($scope);

    my $send_with_id = sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start') {
            $event = { %$event, headers => [@{ $event->{headers} // [] }, [$name, $id]] };
        }
        return $send->($event);
    };
    await $self->app->({ %$scope, 'pagi.request_id' => $id }, $receive, $send_with_id);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::RequestId - Give an HTTP request an ID for tracing

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::RequestId;

    my $wrapped = PAGI::Middleware::RequestId->new->wrap($app);

=head1 DESCRIPTION

The application receives the ID in C<< $scope->{'pagi.request_id'} >>.
It can include that value in logs, and the caller can find the same ID
in the response header. Each HTTP request gets its own scope copy. The
middleware appends its header to a copy of the response start, so the
application can reuse its response headers. Let the middleware add the
ID once if the client expects a single field. Other scope types pass through.

=head1 CONSTRUCTOR ARGUMENTS

=head2 header

Names the field to read and send. The default is C<x-request-id>.
The outgoing field name is lowercase.

=head2 trust_incoming

By default the middleware generates a fresh ID. Set C<trust_incoming> when
an upstream you trust supplies request IDs. Exactly one incoming field
supplies the ID, including an empty value. An absent or repeated field
causes the middleware to generate a fresh ID.

=head2 generator

A callback receiving the original scope and returning a header value.
It runs only when a fresh ID is needed. The default combines a timestamp,
process ID, counter and six random bytes from L<Crypt::URandom> as
hexadecimal groups of 8, 4, 4 and 12 digits.

=head1 COOKBOOK

=head2 Give each worker its own sequence of request IDs

For local tracing, put the worker's process ID and a counter in each ID.
Declare the counter outside the callback so it advances with each request
handled by that worker.

    use v5.40;
    use PAGI::Middleware::RequestId;

    my $counter = 0;
    my $traced = PAGI::Middleware::RequestId->new(
        generator => sub ($scope) { sprintf 'orders-%d-%d', $$, ++$counter },
    )->wrap($app);

In a prefork server, each child inherits the value of C<$counter> at
fork and increments its own copy. If two workers fork when the counter
is 7, both will issue 8 next. Reading C<$$> inside the callback gives
each live worker on the same host its own prefix, such as C<orders-4120-8>
and C<orders-4121-8>.

PIDs can repeat across hosts and after a restart. For tracing across
those boundaries, the default generator also includes a timestamp and
random bytes. Its counter is process-local too.

=head1 SEE ALSO

L<PAGI::Middleware>, L<PAGI::Headers/get_single>

=cut

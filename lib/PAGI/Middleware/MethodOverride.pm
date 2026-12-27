package PAGI::Middleware::MethodOverride;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny {
    header          => 'x-http-method-override',
    param           => '_method',
    check_header    => 1,
    check_param     => 1,
    allowed_methods => sub { [qw(PUT PATCH DELETE)] },
};
use Future::AsyncAwait;
use PAGI::Headers ();
use PAGI::HTTPConnection ();

sub BUILD {
    my ($self, $args) = @_;
    Carp::croak("MethodOverride 'check_form' was removed: it never reads the body; put the method in the form's action URL (?_method=DELETE)")
        if exists $args->{check_form};
    Carp::croak("MethodOverride 'body_buffer' was removed: it never reads the body")
        if exists $args->{body_buffer};
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("MethodOverride has unknown option '$name'") unless $known{$name};
    }
}

sub _override_method {
    my ($self, $scope) = @_;
    if ($self->check_header) {
        my $method = PAGI::Headers->_get_single_from($scope->{headers}, $self->header);
        return $method if defined $method;
    }
    return undef unless $self->check_param && length($scope->{query_string} // '');
    return PAGI::HTTPConnection->new(scope => $scope)->query_param($self->param);
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    if ($scope->{type} eq 'http' && ($scope->{method} // '') =~ /\Apost\z/iaa) {
        my $method = $self->_override_method($scope);
        if ($method) {
            $method =~ tr/a-z/A-Z/;
            if (grep { ($_ =~ tr/a-z/A-Z/r) eq $method } @{ $self->allowed_methods }) {
                $scope = { %$scope, method => $method, 'pagi.original_method' => $scope->{method} };
            }
        }
    }
    await $self->app->($scope, $receive, $send);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::MethodOverride - Let a POST request select another HTTP method

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::MethodOverride;

    my $wrapped = PAGI::Middleware::MethodOverride->new->wrap($app);

    <form method="post" action="/notes/1?_method=PATCH">
        <input name="title">
        <button type="submit">Rename</button>
    </form>

=head1 DESCRIPTION

Wrap the app that dispatches on the HTTP method. For the form above it
receives C<PATCH> in C<< $scope->{method} >> and C<POST> in
C<< $scope->{'pagi.original_method'} >>. The downstream app receives the
original body stream and can read the submitted title itself. Put the
override in the form action or send it in a header.

Only HTTP POST requests are eligible. A single override header takes
precedence, even when its value is empty or outside the allowed list.
When the header is absent or repeated, the middleware checks the query.
If the query parameter is repeated, its last value wins. An allowed value
is uppercased and passed in a copy of the scope. Otherwise the app gets
the original scope.

=head1 CONSTRUCTOR ARGUMENTS

C<header> selects the incoming header, default C<X-HTTP-Method-Override>.
C<param> selects the query parameter, default C<_method>. C<check_header>
and C<check_param> default to true. Set either to zero to disable that
source.

C<allowed_methods> is an arrayref of target methods, compared without
regard to ASCII case. The default is C<[qw(PUT PATCH DELETE)]>. Providing
your own list replaces that default.

    my $wrapped = PAGI::Middleware::MethodOverride->new(
        allowed_methods => ['PATCH'],
        check_header    => 0,
    )->wrap($app);

=head1 SEE ALSO

L<PAGI::Middleware>, L<PAGI::HTTPConnection/query_param>,
L<PAGI::Headers/get_single>

=cut

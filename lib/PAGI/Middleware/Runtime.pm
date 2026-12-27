package PAGI::Middleware::Runtime;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use constant _DEFAULT_HEADER => 'x-runtime';

sub header {
    return _set_header($_[0], @_ == 2 ? $_[1] : _DEFAULT_HEADER) if @_ > 1;
    return exists $_[0]{header} ? $_[0]{header} : _DEFAULT_HEADER;
}

use Class::Tiny { header => _DEFAULT_HEADER, precision => 6 };
use Time::HiRes ();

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

sub call {
    my ($self, $scope, $receive, $send) = @_;
    return $self->app->($scope, $receive, $send) unless $scope->{type} eq 'http';

    my $name = $self->{_header_key} // ($self->header =~ tr/A-Z/a-z/r);
    my $started = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC());
    return $self->app->($scope, $receive, sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start') {
            my $headers = $event->{headers} // [];
            if (grep { ($_->[0] =~ tr/A-Z/a-z/r) eq $name } @$headers) {
                warn "PAGI::Middleware::Runtime: response already has a $name header\n";
            } else {
                my $elapsed = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) - $started;
                my $value = sprintf('%.*f', $self->precision, $elapsed);
                $event = { %$event, headers => [@$headers, [$name, $value]] };
            }
        }
        return $send->($event);
    });
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::Runtime - Add elapsed time to an HTTP response header

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::Runtime;

    my $timed = PAGI::Middleware::Runtime->new->wrap($app);

=head1 DESCRIPTION

Measures the time from entry into the middleware until the application
sends C<http.response.start>. A streaming response can continue writing
its body after that time has been reported. Other scope types pass through.

The timing goes on a copy of the start event so an application can reuse
its headers across requests. If the application already supplied the header,
its value takes precedence and the middleware issues a warning.

=head1 CONSTRUCTOR ARGUMENTS

C<header> names the timing header, default C<x-runtime>. The middleware
writes the name in lowercase. C<precision> gives the number of decimal
places in seconds, default 6.

    my $timed = PAGI::Middleware::Runtime->new(
        app => $app, header => 'server-runtime', precision => 3,
    );

=head1 SEE ALSO

L<PAGI::Middleware>

=cut

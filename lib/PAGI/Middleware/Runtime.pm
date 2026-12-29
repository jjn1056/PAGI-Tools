package PAGI::Middleware::Runtime;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use constant _DEFAULT_HEADER => 'x-runtime';

sub header {
    my ($self, $name) = @_;
    return $self->{header} if @_ == 1 && exists $self->{header};
    return $self->{header} = _DEFAULT_HEADER unless @_ == 2;
    $name =~ tr/A-Z/a-z/ if defined $name;
    return $self->{header} = $name;
}

use Class::Tiny { header => _DEFAULT_HEADER, precision => 6 };
use Time::HiRes ();

sub BUILD {
    my ($self, $args) = @_;
    header($self, $args->{header}) if exists $args->{header};
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    return $self->app->($scope, $receive, $send) unless $scope->{type} eq 'http';

    my $name = $self->header;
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

C<header> names the timing header, default C<x-runtime>. The constructor
and C<header> setter store the name in lowercase. Both reading and
setting C<header> return the lowercase name. If you override C<header>,
return a lowercase field name. C<call> uses that name as supplied.

C<precision> gives the number of decimal places in seconds, default 6.

    my $timed = PAGI::Middleware::Runtime->new(
        app => $app, header => 'server-runtime', precision => 3,
    );

=head1 SEE ALSO

L<PAGI::Middleware>

=cut

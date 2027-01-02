package PAGI::Middleware::Session::State::Cookie;

use v5.24;
use warnings;
use Carp ();
use Class::Tiny qw(expire), {
    cookie_name    => 'pagi_session',
    cookie_options => sub { +{} },
};
use PAGI::HTTPConnection ();
use PAGI::Response ();

sub BUILD {
    my ($self, $args) = @_;
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("State::Cookie has unknown option '$name'. Put cookie attributes in cookie_options")
            unless $known{$name};
    }
}

sub vary { 'Cookie' }

sub extract {
    my ($self, $scope) = @_;
    return PAGI::HTTPConnection->new(scope => $scope)->cookie($self->cookie_name);
}

sub _field {
    my ($self, $value, @extra) = @_;
    return ['set-cookie', PAGI::Response::_set_cookie(
        $self->cookie_name, $value, httponly => 1, samesite => 'Lax',
        %{$self->cookie_options}, @extra,
    )];
}

sub inject {
    my ($self, $headers, $value) = @_;
    my @age = defined $self->expire ? (max_age => $self->expire) : ();
    push @$headers, $self->_field($value, @age);
}

sub clear {
    my ($self, $headers) = @_;
    push @$headers, $self->_field('', max_age => 0, expires => 0);
}

1;

__END__

=head1 NAME

PAGI::Middleware::Session::State::Cookie - Send the session value in a browser cookie

=head1 SYNOPSIS

    use PAGI::Middleware::Session::State::Cookie;

    my $state = PAGI::Middleware::Session::State::Cookie->new(
        cookie_name    => 'shop',
        cookie_options => { secure => 1 },
    );

=head1 DESCRIPTION

Pass this object as C<state> to L<PAGI::Middleware::Session>. The default
cookie is C<pagi_session> with Path=/, HttpOnly and SameSite=Lax.
C<cookie_options> overrides individual L<PAGI::Response/set_cookie>
attributes. Set C<secure> for HTTPS. To keep the cookie across browser
sessions, set C<expire> here to its Max-Age in seconds. The middleware's
C<expire> separately governs how long the record is accepted.

C<extract> reads the cookie, C<inject> appends a Set-Cookie field and
C<clear> expires it with the same path and domain. C<vary> returns Cookie.

=cut

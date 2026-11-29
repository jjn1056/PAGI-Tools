package PAGI::Middleware;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Scalar::Util ();
use Class::Tiny qw(app);

# An app given to new is made a code reference, as wrap makes one.
sub BUILD {
    my ($self, $args) = @_;
    $self->{app} = _application($args->{app}) if exists $args->{app};
    return;
}

# Plack's wrap, on a middleware you've built: it sets app, and returns the
# middleware as an application, a code reference. Building and wrapping are
# two steps so a middleware can be configured before the app it goes
# around exists, and applied later, as a builder does.
sub wrap {
    my ($self, $app) = @_;
    Carp::croak("wrap is called on a middleware you have built: $self->new(...)->wrap(\$app)") unless ref $self;
    $self->app(_application($app));
    return $self->to_app;
}

# The application as a code reference: one already, or an object's to_app.
sub _application {
    my ($app) = @_;
    return $app if ref $app eq 'CODE';
    return $app->to_app if Scalar::Util::blessed($app) && $app->can('to_app');
    Carp::croak('app must be an application: a code reference or an object with to_app');
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware - The base class for PAGI middleware

=head1 SYNOPSIS

    package MyApp::Tag {
        use v5.40;
        use parent 'PAGI::Middleware';
        use Class::Tiny { tag => 'default' };
        use Future::AsyncAwait;

        async sub call ($self, $scope, $receive, $send) {
            await $self->app->({ %$scope, 'myapp.tag' => $self->tag }, $receive, $send);
        }
    }

    my $tag     = MyApp::Tag->new(tag => 'blue');   # configured now
    my $wrapped = $tag->wrap($app);                 # applied to the app: a code reference

=head1 INHERITANCE

    PAGI::Middleware
      PAGI::App
        Class::Tiny::Object

=head1 DESCRIPTION

A middleware is an application that holds the application it wraps. It's
L<Plack::Middleware>'s contract on L<PAGI::App>: you write C<call>, which
does its work around a call to C<< $self->app >>, and C<wrap> gives you the
middleware as an application, a code reference a server can call.

You build a middleware with C<new>, given its options, your class's own
L<Class::Tiny> attributes, as name/value pairs; then C<wrap> applies it to
an app. They're two steps so a middleware can be configured before the app
it goes around exists, kept in a list, and applied later, as a builder or a
framework does:

    my @middleware = (MyApp::Tag->new(tag => 'blue'), PAGI::Middleware::ErrorHandler->new);
    $app = $_->wrap($app) for reverse @middleware;   # the first is outermost

One instance wraps one application: calling C<wrap> on an instance again
replaces its C<app>. To wrap two applications, build two.

=head2 Hand the inner app a copy of the scope

To pass something to the application you wrap, give it a copy of the scope
with your key added, and leave the scope you were given alone:

    await $self->app->({ %$scope, 'myapp.user' => $user }, $receive, $send);

The scope you were given is shared with the layers around you. A key you
set in it leaks out to them, and on a WebSocket it stays there for every
event of the connection. A copy keeps your key for the layers inside you.
The copy is shallow, so what the scope's values point to, the
C<pagi.connection> object say, is still shared, as it must be.

=head1 CONSTRUCTOR ARGUMENTS

C<new> takes your class's own options. C<app>, the application wrapped, is
C<wrap>'s to set.

=head1 METHODS

=head2 wrap

    my $wrapped = MyMiddleware->new(%options)->wrap($app);

Sets the middleware's C<app> to C<$app>, and returns the middleware as an
application, a code reference. Call it on a middleware you've built; on
the class it dies, saying so.

C<$app> is a code reference, or an object with C<to_app>, such as a
L<PAGI::App>; anything else dies.

A subclass may override C<wrap> to return a code reference of its own
making instead. All C<wrap> promises is an application.

=head2 app

    my $inner = $self->app;

The application this middleware wraps, always a code reference. Call it in
your C<call> with C<($scope, $receive, $send)>, and await what it returns.

=head2 call

    async sub call ($self, $scope, $receive, $send) { ... }

Yours to write, as for any L<PAGI::App>.

=head1 SEE ALSO

L<PAGI::App>, L<Plack::Middleware>

=cut

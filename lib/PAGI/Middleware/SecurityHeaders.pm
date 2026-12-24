package PAGI::Middleware::SecurityHeaders;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny ();
use PAGI::Utils ();

my %defaults = (
    x_frame_options           => 'SAMEORIGIN',
    x_content_type_options    => 'nosniff',
    x_xss_protection          => '0',
    referrer_policy           => 'strict-origin-when-cross-origin',
    strict_transport_security => undef,
    content_security_policy   => undef,
    permissions_policy        => undef,
);

sub BUILD {
    my ($self, $args) = @_;
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (keys %$args) {
        Carp::croak("SecurityHeaders has unknown option '$name'")
            unless exists $defaults{$name} || $known{$name};
    }

    # Translate the option names once. An explicit undef drops a default.
    my @headers;
    for my $name (sort keys %defaults) {
        my $value = exists $args->{$name} ? $args->{$name} : $defaults{$name};
        push @headers, [$name =~ tr/_/-/r, $value] if defined $value;
    }
    $self->{headers} = \@headers;
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $app = $self->app;
    return $app->($scope, $receive, $send)
        unless $scope->{type} eq 'http' || $scope->{type} eq 'sse';

    my $https = ($scope->{scheme} // 'http') eq 'https';
    return $app->($scope, $receive, sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start' || $event->{type} eq 'sse.start') {
            my $headers = [@{ $event->{headers} // [] }];
            for my $field (@{$self->{headers}}) {
                next if !$https && $field->[0] eq 'strict-transport-security';
                PAGI::Utils::add_header_unless_present($headers, @$field);
            }
            $event = { %$event, headers => $headers };
        }
        return $send->($event);
    });
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::SecurityHeaders - Supply default security headers for HTTP and SSE

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::SecurityHeaders;

    my $wrapped = PAGI::Middleware::SecurityHeaders->new(
        x_frame_options         => 'DENY',
        content_security_policy => "default-src 'self'",
    )->wrap($app);

=head1 DESCRIPTION

Set a policy once for the application. A route can supply its own value
for any header. For example, with the settings above, a widget can send
C<X-Frame-Options: SAMEORIGIN> while the other pages get C<DENY>.
Run F<examples/middleware/security-headers.pl> to try both pages.

The middleware checks names without regard to case. If a response already
has a field, all its values stay in place. The middleware adds missing
fields to a copy of the header list, so an application can reuse a response.

This applies to HTTP responses, event streams and HTTP refusals of an
event stream. WebSocket and lifespan scopes pass through unchanged.

=head1 CONSTRUCTOR ARGUMENTS

Each value is the string to send. Pass C<undef> to omit a default.
This leaves any value the route supplied in place.

=head2 x_frame_options

Defaults to C<SAMEORIGIN>, allowing a page to be framed by pages on the
same origin. Use C<DENY> to prevent framing. For a list of allowed sites
use the C<frame-ancestors> directive in C<content_security_policy>.

=head2 x_content_type_options

Defaults to C<nosniff>. Give each response the correct C<Content-Type>.

=head2 referrer_policy

Defaults to C<strict-origin-when-cross-origin>. This controls how much of
the referring URL the browser sends on later requests.

=head2 x_xss_protection

The default C<0> disables the deprecated browser filter. Pass C<undef>
to omit this header. See the
L<OWASP guidance|https://cheatsheetseries.owasp.org/cheatsheets/HTTP_Headers_Cheat_Sheet.html#x-xss-protection>.

=head2 strict_transport_security

Omitted by default. When configured, the middleware adds this field only
if C<< $scope->{scheme} >> is C<https>. If a proxy terminates TLS, arrange
for the server or trusted proxy middleware to set the scheme first.

=head2 content_security_policy, permissions_policy

Both are omitted by default. This example limits resource loading to the
same origin and disables the camera.

    my $wrapped = PAGI::Middleware::SecurityHeaders->new(
        content_security_policy => "default-src 'self'",
        permissions_policy      => 'camera=()',
    )->wrap($app);

=head1 COOKBOOK

=head2 Cover preflight responses and error pages

    use v5.40;
    use PAGI::Middleware::CORS;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Middleware::SecurityHeaders;
    use PAGI::Utils qw(with_middleware);

    my $wrapped = with_middleware(
        $app,
        PAGI::Middleware::SecurityHeaders->new,
        PAGI::Middleware::CORS->new(origins => ['https://app.example.com']),
        PAGI::Middleware::ErrorHandler->new,
    );

SecurityHeaders wraps the other two layers. A preflight answered by CORS
and a 403 rendered by ErrorHandler both pass through it on the way out.
A response generated by the server itself bypasses this stack.

=head1 SEE ALSO

L<PAGI::Middleware>, L<PAGI::Middleware::CORS>, L<PAGI::Middleware::ErrorHandler>

=cut

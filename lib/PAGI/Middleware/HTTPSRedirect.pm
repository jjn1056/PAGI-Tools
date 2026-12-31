package PAGI::Middleware::HTTPSRedirect;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny qw(refuse);
use Role::Tiny::With;
use PAGI::Headers ();
use PAGI::HTTPConnection ();
use PAGI::Response::Redirect ();

with 'PAGI::Middleware::Role::BadRequest';

sub BUILD {
    my ($self, $args) = @_;
    Carp::croak('refuse must be a code reference')
        if defined $args->{refuse} && ref($args->{refuse}) ne 'CODE';
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("HTTPSRedirect has unknown option '$name'") unless $known{$name};
    }
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    return $self->app->($scope, $receive, $send)
        unless ($scope->{type} eq 'http' || $scope->{type} eq 'sse')
            && ($scope->{scheme} // 'http') eq 'http';

    my $path = $scope->{raw_path} // $scope->{path};
    return $self->app->($scope, $receive, $send)
        if ($scope->{method} // '') eq 'OPTIONS' && ($path // '') eq '*';

    my $host = PAGI::Headers->valid_host_from($scope->{headers});
    return $self->bad_request($scope, 'invalid_host')->call($scope, $receive, $send)
        unless defined $host;

    # A mount prefix must not turn a relative or empty path into a redirect.
    my $target = defined($path) && $path =~ m{\A/}
        ? PAGI::HTTPConnection->new(scope => $scope)->request_uri : undef;
    return $self->bad_request($scope, 'invalid_target')->call($scope, $receive, $send)
        unless defined $target && $target =~ m{\A/};

    $host =~ s/:0*(?:80|443)\z//;
    return PAGI::Response::Redirect->new(status => 307, url => "https://$host$target")
        ->call($scope, $receive, $send);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::HTTPSRedirect - Redirect HTTP and SSE requests to HTTPS

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Utils qw(with_middleware);
    use PAGI::Middleware::TrustedHosts;
    use PAGI::Middleware::HTTPSRedirect;

    my $app = with_middleware(
        $routes,
        PAGI::Middleware::TrustedHosts->new(hosts => ['shop.test', 'shop.test:80']),
        PAGI::Middleware::HTTPSRedirect->new,
    );

=head1 DESCRIPTION

Use TrustedHosts or enforce the public host at the proxy. This middleware
checks Host syntax but uses the supplied host in the redirect. Behind a
TLS proxy, put ReverseProxy first so the redirect sees the public scheme.

An insecure HTTP or SSE request receives a 307 Temporary Redirect before
the body is read. A client following it keeps the original method. The
destination uses HTTPS, drops explicit ports 80 and 443 and keeps other
ports. L<PAGI::HTTPConnection/request_uri> supplies the full path and query.

Secure requests, C<OPTIONS *>, WebSockets and other scope types pass
through unchanged. Point WebSocket clients directly at C<wss>. Put HSTS
policy in L<PAGI::Middleware::SecurityHeaders>.

=head2 refuse

When a redirect needs a missing, repeated or malformed Host, the reason
is C<invalid_host>. A missing or non-path target gives C<invalid_target>.
Both call C<bad_request> with the incoming scope and reason. See
L<PAGI::Middleware::Role::BadRequest> for the optional C<refuse> callback
and default plain text 400.

=cut

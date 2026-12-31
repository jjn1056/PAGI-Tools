package PAGI::Middleware::TrustedHosts;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny qw(hosts refuse);
use Role::Tiny::With;
use PAGI::Headers ();

with 'PAGI::Middleware::Role::BadRequest';

sub BUILD {
    my ($self, $args) = @_;
    Carp::croak('refuse must be a code reference')
        if defined $args->{refuse} && ref($args->{refuse}) ne 'CODE';
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("TrustedHosts has unknown option '$name'") unless $known{$name};
    }
    my $hosts = $self->hosts;
    Carp::croak('TrustedHosts requires a nonempty hosts array')
        unless ref($hosts) eq 'ARRAY' && @$hosts;
    for my $pattern (@$hosts) {
        my $host = $pattern;
        my $wildcard = defined($host) && !ref($host) && $host =~ s/\A\*\.//;
        Carp::croak('Invalid hosts pattern in TrustedHosts')
            unless defined PAGI::Headers->_valid_host_value($host)
                && !($wildcard && $host =~ /\A(?:\[|[0-9.]+(?::|\z))/);
    }
}

sub _allowed {
    my ($self, $host) = @_;
    $host =~ tr/A-Z/a-z/;
    for my $pattern (@{$self->hosts}) {
        my $rule = $pattern =~ tr/A-Z/a-z/r;
        # Keep the leading dot. The validated name must have a whole
        # label before it. Any explicit port remains part of the rule.
        if ($rule =~ s/\A\*//) {
            return 1 if length($host) > length($rule) && substr($host, -length($rule)) eq $rule;
        } else {
            return 1 if $host eq $rule;
        }
    }
    return 0;
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    if ($scope->{type} =~ /\A(?:http|sse|websocket)\z/) {
        my $host = PAGI::Headers->valid_host_from($scope->{headers});
        return $self->bad_request($scope, 'invalid_host')->call($scope, $receive, $send)
            unless defined $host && $self->_allowed($host);
    }
    return $self->app->($scope, $receive, $send);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::TrustedHosts - Require a single allowed Host before calling the application

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::TrustedHosts;

    my $app = PAGI::Middleware::TrustedHosts->new(
        hosts => ['example.com', '*.example.com', 'example.com:8443'],
    )->wrap($routes);

=head1 DESCRIPTION

On HTTP, SSE and WebSocket requests, check the Host field before the
application runs. Put this middleware before HTTPSRedirect so a redirect
can only point to an allowed host. Other scope types pass through.

=head2 hosts

Supply a nonempty array of exact hosts or DNS suffixes starting with
C<*.>. Matching ignores ASCII case. C<*.example.com> matches
C<a.b.example.com> but excludes C<example.com>. List both forms to allow
both. Ports match exactly, even on a wildcard. List C<example.com:80>
separately from C<example.com>. Enclose IPv6 literals in brackets.

=head2 refuse

A missing, repeated, malformed or disallowed Host calls
C<bad_request($scope, 'invalid_host')>. The default response is a plain
text 400. Supply a C<refuse> callback or override the method as described
in L<PAGI::Middleware::Role::BadRequest>. No server address is substituted.

=cut

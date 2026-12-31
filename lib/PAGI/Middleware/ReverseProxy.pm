package PAGI::Middleware::ReverseProxy;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny qw(refuse);
use Role::Tiny::With;
use Socket qw(AF_INET AF_INET6 inet_pton);
use PAGI::Headers ();

with 'PAGI::Middleware::Role::BadRequest';

# Some inet_pton implementations accept zone IDs, leading zeroes in
# IPv4 octets or a valid prefix before a NUL. Require a whole literal.
sub _packed {
    my ($address) = @_;
    return undef unless defined $address && $address =~ /\A[0-9A-Fa-f:.]+\z/;
    return undef if $address =~ /(?:\A|[.:])0[0-9]+\./ || $address =~ /\.0[0-9]+\z/;
    my $family = index($address, ':') < 0 ? AF_INET : AF_INET6;
    return scalar inet_pton($family, $address);
}

sub BUILD {
    my ($self, $args) = @_;
    Carp::croak('refuse must be a code reference')
        if defined $args->{refuse} && ref($args->{refuse}) ne 'CODE';
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (sort keys %$args) {
        Carp::croak("ReverseProxy has unknown option '$name'")
            unless $name eq 'trusted_proxies' || $known{$name};
    }
    my $rules = $args->{trusted_proxies};
    Carp::croak('ReverseProxy requires a nonempty trusted_proxies array')
        unless ref($rules) eq 'ARRAY' && @$rules;

    for my $rule (@$rules) {
        my $invalid = 'Invalid entry in trusted_proxies';
        Carp::croak($invalid) unless defined($rule) && !ref($rule) && $rule !~ /\0/;
        if ($rule =~ m{\A/}) {
            $self->{sockets}{$rule} = 1;
            next;
        }
        my ($address, $bits) = $rule =~ m{\A([^/]+)(?:/([0-9]+))?\z};
        my $packed = _packed($address) // Carp::croak($invalid);
        my $width = 8 * length $packed;
        $bits //= $width;
        Carp::croak($invalid) if $bits > $width;
        push @{$self->{networks}{$width}}, unpack("B$bits", $packed);
    }
}

# Keep the two families separate, even for /0 and IPv4-mapped addresses.
sub _trusted {
    my ($self, $packed) = @_;
    my $networks = $self->{networks}{8 * length $packed} // return 0;
    my $address = unpack('B*', $packed);
    for my $prefix (@$networks) {
        return 1 if index($address, $prefix) == 0;
    }
    return 0;
}

sub _trusted_peer {
    my ($self, $scope) = @_;
    if (my $client = $scope->{client}) {
        my $packed = _packed($client->[0]) // return 0;
        return $self->_trusted($packed);
    }
    my $server = $scope->{server} // return 0;
    return @$server == 2 && defined($server->[0]) && !defined($server->[1])
        && $self->{sockets}{$server->[0]};
}

sub _forwarded_client {
    my ($self, $fields) = @_;
    my $client;
    for my $hop (reverse split /,/, join(',', @$fields), -1) {
        $hop =~ s/\A[ \t]+|[ \t]+\z//g;
        my $packed = _packed($hop) // return undef;
        $client = $hop;
        last unless $self->_trusted($packed);
    }
    return $client;
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    return $self->app->($scope, $receive, $send)
        unless $scope->{type} =~ /\A(?:http|sse|websocket)\z/ && $self->_trusted_peer($scope);

    my $headers = PAGI::Headers->new($scope->{headers});
    my %changes;
    my $fields = $headers->get_all('x-forwarded-for');
    if (@$fields) {
        my $client = $self->_forwarded_client($fields);
        return $self->bad_request($scope, 'invalid_client')->call($scope, $receive, $send)
            unless defined $client;
        $changes{client} = [$client, 0];
        $changes{'pagi.original_client'} = $scope->{client} if $scope->{client};
    }

    my $proto = $headers->get_all('x-forwarded-proto');
    if (@$proto) {
        return $self->bad_request($scope, 'invalid_scheme')->call($scope, $receive, $send)
            unless @$proto == 1 && $proto->[0] =~ /\A[ \t]*(https?)[ \t]*\z/iaa;
        my $scheme = $1 =~ tr/A-Z/a-z/r;
        $scheme =~ s/\Ahttp/ws/ if $scope->{type} eq 'websocket';
        $changes{scheme} = $scheme;
    }

    $scope = { %$scope, %changes } if %changes;
    return $self->app->($scope, $receive, $send);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::ReverseProxy - Read the client and scheme from trusted proxies

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::ReverseProxy;

    my $app = PAGI::Middleware::ReverseProxy->new(
        trusted_proxies => ['127.0.0.1', '::1', '10.0.0.0/8'],
    )->wrap($routes);

=head1 DESCRIPTION

Put this middleware outside consumers of the scheme or client address,
including AccessLog, Maintenance, SecurityHeaders and HTTPSRedirect.
The last trusted proxy must set or remove C<X-Forwarded-For> and
C<X-Forwarded-Proto> consistently. Pass the public host and any explicit
port in C<Host>. The middleware leaves headers and C<server> alone and
ignores other forwarding fields, including C<X-Forwarded-Host>.

=head2 trusted_proxies

Supply a nonempty array of IP addresses, CIDR networks or absolute Unix
listener paths. IPv4 and IPv6 match separately. For an IPv4-mapped IPv6
peer, list its IPv6 address. Without a client address, only a configured
Unix listener matching the scope's server pair qualifies. Restrict access
to that socket. Any process able to connect can supply these headers.

On HTTP, SSE and WebSocket requests from a trusted peer, read
C<X-Forwarded-For> from right to left across fields. Stop at the first
address outside the trusted list, or take the leftmost address if all
are trusted. The inner scope gets C<client> set to that address and port
zero (unknown), with the original pair in C<pagi.original_client> if
there was one. Without this field the client stays unchanged.

A single C<X-Forwarded-Proto> of C<http> or C<https> sets C<scheme>.
On WebSocket scopes these become C<ws> and C<wss>. Without the field
the original scheme stands. Unlisted peers get no changes.

=head2 refuse

An empty or malformed address reached during the walk gives
C<invalid_client>. A repeated or invalid scheme gives C<invalid_scheme>.
Both call C<bad_request> with the incoming scope and reason before
changing the scope. See L<PAGI::Middleware::Role::BadRequest> for the
optional C<refuse> callback and default plain text 400.

=cut

package PAGI::Middleware::CORS;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Carp ();
use Class::Tiny {
    origins        => sub { ['*'] },
    methods        => sub { [qw(GET POST PUT DELETE PATCH OPTIONS)] },
    headers        => sub { [qw(Content-Type Authorization X-Requested-With)] },
    expose_headers => sub { [] },
    credentials    => 0,
    max_age        => 86400,
};
use PAGI::Headers ();
use PAGI::Response ();
use PAGI::Utils ();

sub BUILD {
    my ($self, $args) = @_;
    # A misspelled origins option would leave the resource public.
    my %known = map { $_ => 1 } Class::Tiny->get_all_attributes_for(ref $self);
    for my $name (keys %$args) {
        Carp::croak("CORS has unknown option '$name'") unless $known{$name};
    }
    Carp::croak('CORS credentials require explicit origins, without a wildcard')
        if $self->credentials && grep { $_ eq '*' } @{$self->origins};
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $app = $self->app;
    return $app->($scope, $receive, $send)
        unless $scope->{type} eq 'http' || $scope->{type} eq 'sse';

    my $origin = PAGI::Headers->_get_single_from($scope->{headers}, 'origin');
    my $preflight = $scope->{method} eq 'OPTIONS' && length($origin)
        && length(PAGI::Headers->_get_single_from($scope->{headers}, 'access-control-request-method'));
    my $public = grep { $_ eq '*' } @{$self->origins};
    my @fields = $self->_policy_headers($public ? '*' : $origin, $preflight);

    if ($preflight) {
        push @fields, ['vary', 'Origin'] unless $public;
        return PAGI::Response->new(status => 204, headers => \@fields)->call($scope, $receive, $send);
    }

    return $app->($scope, $receive, sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start' || $event->{type} eq 'sse.start') {
            my $headers = _response_headers($event->{headers}, \@fields, !$public);
            $event = { %$event, headers => $headers };
        }
        return $send->($event);
    });
}

sub _policy_headers {
    my ($self, $origin, $preflight) = @_;
    return () unless length($origin) && grep { $_ eq $origin } @{$self->origins};

    my @fields = (['access-control-allow-origin', $origin]);
    push @fields, ['access-control-allow-credentials', 'true'] if $self->credentials;
    if ($preflight) {
        push @fields,
            ['access-control-allow-methods', join(', ', @{$self->methods})],
            ['access-control-allow-headers', join(', ', @{$self->headers})],
            ['access-control-max-age', $self->max_age];
    } elsif (@{$self->expose_headers}) {
        push @fields, ['access-control-expose-headers', join(', ', @{$self->expose_headers})];
    }
    return @fields;
}

# Replace the app's policy even when this origin gets no permission.
# Never edit pairs in place. The same response can serve several origins.
sub _response_headers {
    my ($headers, $fields, $vary) = @_;
    my @out;
    for my $pair (@{ $headers // [] }) {
        my $name = lc $pair->[0];
        next if $name =~ /\Aaccess-control-(?:allow-origin|allow-credentials|expose-headers)\z/;
        push @out, $pair;
    }
    PAGI::Utils::merge_vary(\@out, 'Origin') if $vary;
    return [@out, @$fields];
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::CORS - Share HTTP responses and event streams across origins

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::CORS;

    my $wrapped = PAGI::Middleware::CORS->new(
        origins     => ['https://app.example.com'],
        credentials => 1,
    )->wrap($app);

=head1 DESCRIPTION

Use CORS to tell a browser which sites may read a response. An ordinary
request still reaches your app even when its origin isn't allowed.
Check authorization in the app and protect requests that change state
against CSRF.

An C<OPTIONS> request with both C<Origin> and C<Access-Control-Request-Method>
is a preflight. The middleware answers it with an empty 204 without
calling the app. For an allowed origin the response lists the configured
methods and request headers. The browser checks those lists. A 204 alone
grants no access. Other C<OPTIONS> requests reach the app.

For HTTP and SSE the middleware edits a copy of the response start,
including an HTTP refusal of an event stream. Its policy replaces any
C<Access-Control-Allow-Origin>, C<Access-Control-Allow-Credentials> and
C<Access-Control-Expose-Headers> from the app. WebSocket handshakes pass
through. Check their C<Origin> separately before accepting.

=head1 CONSTRUCTOR ARGUMENTS

=head2 origins

An array reference of exact origins, including scheme and any non-default
port, with no path or trailing slash. For example,
C<['https://app.example.com', 'http://localhost:3000']>. A missing,
repeated or unlisted origin gets no permission. The middleware merges
C<Origin> into C<Vary> even on those responses, so a cache can distinguish
them from responses to an allowed origin.

The default C<['*']> makes the resource public. It sends
C<Access-Control-Allow-Origin: *> even without an C<Origin> request header,
so caches need no extra C<Vary> field.

=head2 credentials

Set to 1 to allow the browser to share a response to a credentialed
request, for example one carrying cookies. Defaults to 0. With credentials
enabled, C<new> requires explicit origins and rejects C<*>.

=head2 methods, headers, max_age

C<methods> lists the methods advertised on preflight. The default is
C<[qw(GET POST PUT DELETE PATCH OPTIONS)]>. C<headers> lists the request
headers a browser may send. It defaults to
C<[qw(Content-Type Authorization X-Requested-With)]>. C<max_age> gives
the preflight cache lifetime in seconds, default 86400.

=head2 expose_headers

An array reference of extra response headers the browser may show to
JavaScript. For example, set C<< expose_headers => ['X-Total-Count'] >>
so a client can read a page count. Defaults to an empty list.

=head1 COOKBOOK

=head2 Call a JSON API from a browser app

A dashboard at C<https://app.example.com> loads a page of orders from
C<https://api.example.com>. It sends a bearer token and reads the total
number of orders from the API's C<X-Total-Count> response header.

Wrap the API with CORS. Put the dashboard's origin in C<origins> because
that's where the JavaScript runs.

    use v5.40;
    use PAGI::Middleware::CORS;

    my $app = PAGI::Middleware::CORS->new(
        origins        => ['https://app.example.com'],
        methods        => ['GET'],
        headers        => ['Authorization'],
        expose_headers => ['X-Total-Count'],
    )->wrap($api);

On the dashboard, pass the user's token to C<loadOrders>.

    async function loadOrders(token) {
        const response = await fetch('https://api.example.com/orders?page=1', {
            headers: { Authorization: 'Bearer ' + token }
        });
        if (!response.ok) throw new Error('Orders request failed: ' + response.status);

        const orders = await response.json();
        const total = response.headers.get('X-Total-Count');
        return { orders, total };
    }

Put CORS outside any authentication middleware. The browser first
sends an C<OPTIONS> preflight without the token. C<headers> tells it
that it may send C<Authorization> on the GET. The API checks the token
and supplies C<X-Total-Count>. C<expose_headers> lets JavaScript read
that header.

=head2 Let a browser read an upload error

    use v5.40;
    use PAGI::Middleware::BodyLimit;
    use PAGI::Middleware::CORS;
    use PAGI::Middleware::ErrorHandler;
    use PAGI::Utils qw(with_middleware);

    my $app = with_middleware(
        $upload,
        PAGI::Middleware::CORS->new(origins => ['https://app.example.com']),
        PAGI::Middleware::ErrorHandler->new,
        PAGI::Middleware::BodyLimit->new(max_bytes => 65_536),
    );

Put CORS first so it wraps ErrorHandler. When BodyLimit rejects an upload,
ErrorHandler sends a 413 through CORS. JavaScript on the allowed site
can then read the error. If the server itself generates a 500 after the
app fails, the response never passes through this stack.

Run F<examples/middleware/cors.pl> to compare a preflight, a successful
POST and a rejected upload.

To cover unexpected failures too, see
L<PAGI::Middleware::ServerError/Let a browser read the request ID on a 413 or 500>.

=head1 SEE ALSO

L<PAGI::Middleware>, L<PAGI::Middleware::ErrorHandler>,
L<Fetch Standard|https://fetch.spec.whatwg.org/#http-cors-protocol>

=cut

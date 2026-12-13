package PAGI::HTTPConnection;

use v5.24;
use warnings;
use Carp ();
use Class::Tiny qw(scope scheme server root_path query_string headers cookies);
use PAGI::Utils ();
use Hash::MultiValue ();
use PAGI::Headers ();
use PAGI::State ();
use URI 5.34 ();
use URI::Escape ();

sub BUILD {
    my ($self, $args) = @_;
    $self->prepare($args);
}

sub state        { return $_[0]{_state} //= PAGI::State->new(source => $_[0]) }
sub connection   { return $_[0]->scope->{'pagi.connection'} }
sub transport    { return $_[0]->scope->{'pagi.transport'} }
sub client       { return $_[0]->scope->{client} }
sub http_version { return $_[0]->scope->{http_version} // '1.1' }

sub is_closed         { return !$_[0]->connection->is_connected }
sub disconnect_reason { return $_[0]->connection->disconnect_reason }
sub disconnect_detail { return $_[0]->connection->disconnect_detail }

sub cookie {
    my ($self, $name) = @_;
    return $self->cookies->{$name};
}

sub path         { return $_[0]{path}        // Carp::croak('this scope has no path') }
sub raw_path     { return $_[0]{raw_path}    // Carp::croak('this scope has no path') }
sub request_uri  { return $_[0]{request_uri} // Carp::croak('this scope has no path') }

sub uri {
    my ($self) = @_;
    my $path = $self->raw_path;
    my $uri = $self->_uri_origin;
    $uri->path($path);
    my $query = $self->query_string;
    $uri->query($query) if length $query;
    return $uri;
}

sub base_uri {
    my ($self) = @_;
    my $uri = $self->_uri_origin;
    $uri->path(_encode_path($self->root_path . '/'));
    return $uri;
}

sub _uri_origin {
    my ($self) = @_;
    my $uri = URI->new($self->scheme . ':');
    my @hosts = @{ $self->headers->get_all('host') };
    Carp::croak('Multiple Host fields cannot supply a URI authority') if @hosts > 1;
    if (length $hosts[0]) {
        Carp::croak('Host cannot contain userinfo') if $hosts[0] =~ /@/;
        $uri->authority($hosts[0]);
        return $uri;
    }
    my ($host, $port) = @{ $self->server // [] };
    Carp::croak('No network authority in scope') unless length $host && defined $port;
    $uri->host($host);
    $uri->port($port) unless $port == $uri->default_port;
    return $uri;
}

sub path_params {
    my ($self) = @_;
    return $self->scope->{path_params} // {};
}

sub path_param {
    my ($self, $name) = @_;
    return $self->path_params->{$name};
}

sub query_params {
    my ($self, %opts) = @_;
    my $raw = delete $opts{raw} ? 1 : 0;
    my $strict = delete $opts{strict} && !$raw ? 1 : 0;
    Carp::croak('Unknown options to query_params: ' . join(', ', sort keys %opts)) if %opts;

    return $self->{query_params} unless $raw || $strict;
    my $cache_key = $raw ? '_query_raw' : '_query_strict';
    return $self->{$cache_key} //= $self->prepare_query_params(
        $self->query_string, raw => $raw, strict => $strict);
}

sub query_param {
    my ($self, $name, @opts) = @_;
    return $self->query_params(@opts)->get($name);
}

sub prepare {
    my ($self) = @_;
    my $scope = $self->scope;
    $self->{query_string} = $scope->{query_string} // '';
    utf8::downgrade($self->{query_string}, 1) or Carp::croak('query_string must contain bytes');
    my ($path, $root_path, $raw_path) = @{$scope}{qw(path root_path raw_path)};
    $self->{root_path} = $root_path // '';
    $self->{scheme} = $scope->{scheme} // (($scope->{type} // '') eq 'websocket' ? 'ws' : 'http');
    $self->{server} = defined $scope->{server} ? [@{ $scope->{server} }] : undef;
    $self->{path} = $path;
    $self->{raw_path} = $self->prepare_raw_path($path, $self->root_path, $raw_path);
    if (defined $self->{raw_path}) {
        utf8::downgrade($self->{raw_path}, 1) or Carp::croak('raw_path must contain bytes');
    }
    $self->{request_uri} = $self->prepare_request_uri($self->{raw_path}, $self->query_string);
    $self->{headers} = $self->prepare_headers($scope->{headers} // []);
    $self->{cookies} = $self->prepare_cookies($self->headers);
    $self->{query_params} = $self->prepare_query_params($self->query_string, raw => 0, strict => 0);
    return;
}

sub prepare_raw_path {
    my ($self, $path, $root_path, $raw_path) = @_;
    return $raw_path if defined $raw_path;
    return undef unless defined $path;

    $root_path //= '';
    $root_path =~ s{/+\z}{};
    return _encode_path($root_path . $path);
}

sub _encode_path { return URI::Escape::uri_escape_utf8($_[0], '^A-Za-z0-9._~/-') }

sub prepare_request_uri {
    my ($self, $raw_path, $query) = @_;
    return undef unless defined $raw_path;
    $raw_path =~ s{\A/{2,}}{/};
    my $target = URI->new('');
    $target->path($raw_path);
    $target->query($query) if length $query;
    return $target->as_string;
}

sub prepare_headers {
    my ($self, $pairs) = @_;
    return PAGI::Headers->new($pairs);
}

sub prepare_cookies {
    my ($self, $headers) = @_;
    my %cookies;
    for my $field (@{ $headers->get_all('cookie') }) {
        for my $piece (split /;/, $field) {
            my ($name, $value) = split /=/, $piece, 2;
            next unless defined $value;
            for ($name, $value) { s/\A[ \t]+//; s/[ \t]+\z// }
            if ($value =~ s/\A"(.*)"\z/$1/s) {
                $value =~ s/\\\\/\\/g;
                $value =~ s/\\"/"/g;
            }
            $cookies{$name} = $value;
        }
    }
    return \%cookies;
}

sub prepare_query_params {
    my ($self, $query, %opts) = @_;
    my $mode = $opts{raw} ? 'raw' : $opts{strict} ? 'strict' : 'text';
    my @pairs;
    for my $part (split /[&;]/, $query) {
        next unless length $part;
        my ($key, $value) = split /=/, $part, 2;
        push @pairs, map { PAGI::Utils::_decode_url_component($_, $mode) } ($key, $value);
    }
    return Hash::MultiValue->new(@pairs);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::HTTPConnection - Read request metadata from a PAGI scope

=head1 SYNOPSIS

    use v5.40;
    use PAGI::HTTPConnection;

    sub incoming_request_id ($scope) {
        my $conn = PAGI::HTTPConnection->new(scope => $scope);
        return $conn->headers->get_single('x-request-id');
    }

=head1 DESCRIPTION

An HTTP, WebSocket or SSE application can read the incoming request
headers, cookies and query parameters from its scope before doing any I/O.
Middleware can use the same reader with just the scope it received.

=head1 METHODS

=head2 new

    my $conn = PAGI::HTTPConnection->new(scope => $scope);

Pass the scope supplied by the server. Subclasses inherit the L<Class::Tiny>
constructor and can declare additional named arguments.

Treat the accessors as readers. For example, changing C<query_string>
after construction leaves the prepared query parameters unchanged.
To use a different scope, build a new connection.

=head2 scope

Returns the original PAGI scope hash reference.

=head2 state

    my ($pool, $queue) = $conn->state->get_many(qw(db queue));

Returns a read-only L<PAGI::State> view of this scope's application state.
The connection creates the reader on first access. A request can use the
shared resources installed at lifespan startup.

=head2 connection

Returns the server's C<pagi.connection> object for this request. For
example, C<< $conn->connection->is_connected >> reads its current state.
See L<PAGI::Spec::Www/Connection State>.

=head2 is_closed

True once this scope has ended, whether the request completed normally
or the client went away. The server may reuse the HTTP connection for
another request. A WebSocket or SSE stream can still be waiting for its
handshake, or already closing, while C<is_closed> is false.

This method and the two below read the server's C<pagi.connection>
handle without consuming any incoming events. If you build the scope
yourself, include that handle to use these methods.

=head2 disconnect_reason, disconnect_detail

After an abnormal end, C<disconnect_reason> returns a token such as
C<client_closed>. Use that token to decide what to do. The server may
also supply C<disconnect_detail>, free text for your logs. Both return
C<undef> while the scope is live and after normal completion.

=head2 transport

Returns the server's C<pagi.transport> object, or C<undef> when the server
does not provide one. A transport can report how many bytes are waiting
to be written to the client:

    my $transport = $conn->transport;
    my $queued = defined $transport ? $transport->buffered_amount : undef;

See L<PAGI::Spec::Www/Transport Flow Control>.

=head2 client

Returns the server's C<[host, port]> arrayref for the remote peer, or
C<undef> when the server omitted the endpoint.

=head2 server

Returns the local endpoint captured from the scope: C<[host, port]> for
a network listener, C<[path, undef]> for a Unix socket, or C<undef> when
omitted. The URI readers use the network endpoint as their Host fallback.

=head2 scheme

Returns the request scheme. The default is C<http> for HTTP and SSE and
C<ws> for WebSocket. Both L</uri> and L</base_uri> use this reader.

=head2 root_path

Returns the decoded mount prefix, such as C</shop/reports>, or the empty
string at the root. L</base_uri> and the L</raw_path> fallback use this
reader, so a subclass can override the mount in one place.

=head2 http_version

Returns the HTTP version string from the scope, such as C<1.0>, C<1.1> or
C<2>. The default is C<1.1>.

=head2 path

The decoded path within the application. A request for
C</shop/orders/a%2Fb> under a C</shop> mount has path C</orders/a/b>.
The reader raises C<this scope has no path> if the scope omitted it.

=head2 raw_path

The full path bytes as received, including the mount prefix and the
original percent escapes. In the example above this is C</shop/orders/a%2Fb>.
In a hand-built scope, supply decoded text in C<path> or wire bytes in C<raw_path>.
When the server omits C<raw_path>, preparation joins C<root_path> and
C<path> and percent-encodes the result as UTF-8. Only a supplied raw path
can tell you whether the client encoded a slash.

=head2 request_uri

The full path and query prepared at construction, useful for a log entry
or a redirect back to the current resource. For example,
C</shop/orders/a%2Fb?tag=a+b&tag=c> preserves the order and encoding of
the query. Bytes a URI cannot hold are escaped, a literal question mark
in the path becomes C<%3F>, and multiple leading slashes become one.
C<raw_path> and C<request_uri> both raise C<this scope has no path> when
the scope supplies neither path source.

=head2 uri

    my $next = $conn->uri;
    $next->query_param(page => 2);

Returns a fresh L<URI> for the absolute request URL. You can edit it or
stringify it without affecting subsequent calls. The scheme comes from
the scope and defaults to C<http> for HTTP and SSE, or C<ws> for WebSocket.
The authority comes from the Host header, falling back to the scope's
network server address. A Unix socket path alone cannot supply a host.

The URL preserves the full encoded path, including a leading double slash,
and the original query until you edit it. Use L</query_param> for PAGI's
decoded request parameters. On the URI object, C<query_param> follows
L<URI>'s conventions: it returns bytes and its scalar form reads the first
value of a repeated parameter.

=head2 base_uri

    my $asset = URI->new_abs('assets/report.css', $conn->base_uri);

Returns a fresh L<URI> for the current application's mount, with a trailing
slash and no query. For a reports app mounted under C</shop/reports>, the
base is C<https://example.org/shop/reports/> and the example resolves to
C<https://example.org/shop/reports/assets/report.css>. At the deployment
root the base path is C</>.

=head2 path_params

    my $captures = $conn->path_params;

Returns the current route's capture hashref from C<< $scope->{path_params} >>.
A router can install or replace it after the connection is constructed.
Each lookup sees the latest match on that scope. Before a router supplies
captures, the reader returns an empty hashref.

=head2 path_param

    my $id = $conn->path_param('id');
    my $tab = $conn->path_param('tab') // 'summary';

Returns the named capture as supplied by the router, or C<undef> when
the name is absent. A framework that stores captures on its own match object can
override C<path_params> and inherit this lookup.

=head2 headers

Returns the read-only L<PAGI::Headers> built from the scope's header
pairs at construction. A middleware that passes a modified scope
downstream can build a connection from that scope to read its headers.

=head2 cookies

    my $cookies = $conn->cookies;

Returns the hashref of cookie names and values prepared at construction.
Preparation reads every C<Cookie> header in order. A
semicolon separates cookies, and the first equals sign separates a name
from its value. Pieces without an equals sign are skipped. Names are
case-sensitive. When a name occurs more than once, its last value wins.

Surrounding spaces and tabs are trimmed. Double-quoted values lose their
outer quotes, and escaped quotes and backslashes inside are unescaped.
Percent escapes, plus signs and commas are preserved. Decode the value
according to how your application wrote it. See L<PAGI::Response/set_cookie>.

=head2 cookie

    my $theme = $conn->cookie('theme') // 'light';

Returns the named cookie's value, including an empty string for C<theme=>,
or C<undef> when the name is absent.

=head2 query_string

Returns the query bytes captured at construction, or the empty string
when the request has no query string. In a hand-built scope, supply the
query as it would appear on the wire. For example, C<q=caf%C3%A9> gives
C<query_param('q')> the decoded value C<"caf\x{e9}">. A character above
U+00FF in C<query_string> or C<raw_path> raises an error at construction.

=head2 query_params

    my $params = $conn->query_params;
    my @tags   = $params->get_all('tag');
    my @pairs  = $params->flatten;

Returns a L<Hash::MultiValue> with the pairs in received order. Both C<&>
and C<;> separate pairs. A bare key and a key followed by C<=> each have
an empty string as their value. Keys and values are percent-decoded, with
C<+> read as space, then decoded as UTF-8.

By default invalid UTF-8 is replaced with U+FFFD. Pass C<< strict => 1 >>
to raise a decoding error, or C<< raw => 1 >> for the percent-decoded
bytes. Raw mode skips UTF-8 decoding even when C<strict> is set.
The default collection is prepared at construction. Strict and raw
collections are prepared from the same bytes on first use and cached
separately on the connection.

    my @tags = $conn->query_params(raw => 1)->get_all('tag');

=head2 query_param

    my $tag = $conn->query_param('tag');

Returns the last value of that name, or C<undef> for an absent name.
To check whether the caller supplied a parameter, use C<defined>:

    my $has_debug = defined $conn->query_param('debug');

This is true for C<?debug>, C<?debug=> and C<?debug=0>. The first two
return the empty string and the third returns C<'0'>. All three values
are false in a boolean test. If you already have the collection, you
can use Perl's ordinary key test:

    my $params = $conn->query_params;
    my $has_debug = exists $params->{debug};

For C<?tag=perl&tag=async>, C<< $conn->query_param('tag') >> returns
C<async>. Use C<< $conn->query_params->get_all('tag') >> in list context
for both values.

Pass C<< raw => 1 >> to read the value as bytes. For C<?q=caf%C3%A9>:

    my $text  = $conn->query_param('q');           # "caf\x{e9}"
    my $bytes = $conn->query_param('q', raw => 1); # "caf\xC3\xA9"

Raw mode still expands percent escapes and turns C<+> into a space.
It skips UTF-8 decoding for both names and values. To read text and
raise an error on invalid UTF-8, use C<< $conn->query_param('q', strict => 1) >>.
The default replaces invalid UTF-8 with U+FFFD. C<< raw => 1 >> takes
precedence when both options are set.

=head1 SUBCLASSING

=head2 prepare($args)

C<BUILD> calls C<prepare> once with the constructor arguments as a hashref.
L<Class::Tiny> has already stored C<scope> and the values passed for
attributes your subclass declares. You can read them before calling
C<< $self->SUPER::prepare($args) >>.

The base implementation captures the query string and decoded path.
It calls C<prepare_raw_path> and passes the result to C<prepare_request_uri>.
It then calls C<prepare_headers>, C<prepare_cookies> and C<prepare_query_params>
in order, storing each return value for its reader.

=head2 prepare_raw_path($path, $root_path, $raw_path)

Receives the scope's path, the value of L</root_path>, and the scope's
raw path. Either scope path may be C<undef>. Return the full encoded path
bytes, or C<undef> if there is no path source.

=head2 prepare_request_uri($raw_path, $query_string)

Receives the prepared raw path and the captured query bytes. Return the
request target, or C<undef> if the raw path is absent. Overriding just
C<prepare_raw_path> changes the input to this hook as well.

=head2 prepare_headers($pairs)

Receives the scope's header pairs (an empty arrayref if absent) and returns
a L<PAGI::Headers> reader. Treat the supplied pairs as belonging to the
scope.

=head2 prepare_cookies($headers)

Receives the prepared headers and returns a hashref of cookie names and
values. For example, an application that renamed a cookie can accept the
old spelling until existing cookies expire:

    package MyApp::Connection {
        use v5.40;
        use parent 'PAGI::HTTPConnection';

        sub prepare_cookies ($self, $headers) {
            my $cookies = $self->SUPER::prepare_cookies($headers);
            $cookies->{color} //= $cookies->{colour} if exists $cookies->{colour};
            return $cookies;
        }
    }

=head2 prepare_query_params($query_string, raw => $raw, strict => $strict)

Receives the original query bytes and the effective decoding options as
booleans. Raw mode passes C<< strict => 0 >>. Return a L<Hash::MultiValue>
for this mode. Construction requests the default mode (both options zero).
C<query_params> caches a successful raw or strict result on first use.

=cut

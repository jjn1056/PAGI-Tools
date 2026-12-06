package PAGI::HTTPConnection;

use v5.24;
use warnings;
use Carp ();
use Class::Tiny;
use Encode ();
use Hash::MultiValue ();
use PAGI::Headers ();

sub BUILD {
    my ($self, $args) = @_;
    $self->prepare($args);
}

sub scope   { return $_[0]{scope} }
sub connection { return $_[0]->scope->{'pagi.connection'} }
sub transport  { return $_[0]->scope->{'pagi.transport'} }

sub headers { return $_[0]{headers} }
sub cookies { return $_[0]{cookies} }

sub cookie {
    my ($self, $name) = @_;
    return $self->cookies->{$name};
}

sub query_string { return $_[0]{query_string} }
sub path         { return $_[0]{path}        // Carp::croak('this scope has no path') }
sub raw_path     { return $_[0]{raw_path}    // Carp::croak('this scope has no path') }
sub request_uri  { return $_[0]{request_uri} // Carp::croak('this scope has no path') }

sub path_params {
    my ($self, %opts) = @_;
    my $strict = delete $opts{strict};
    Carp::croak('Unknown options to path_params: ' . join(', ', sort keys %opts)) if %opts;

    my $params = $self->scope->{path_params};
    Carp::croak('path_params not set in scope (no router configured?). Pass strict => 0 to allow this.')
        if $strict && !defined $params;
    return $params // {};
}

sub _default_path_param_strict_opt { return 1 }

sub path_param {
    my ($self, $name, %opts) = @_;
    my $strict = exists $opts{strict} ? delete $opts{strict} : $self->_default_path_param_strict_opt;
    Carp::croak('Unknown options to path_param: ' . join(', ', sort keys %opts)) if %opts;

    my $params = $self->path_params;
    if ($strict && !exists $params->{$name}) {
        my @names = sort keys %$params;
        Carp::croak("path_param '$name' not found. "
            . (@names ? 'Available: ' . join(', ', @names) : 'No path params set (no router?)'));
    }
    return $params->{$name};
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
    my ($self, $args) = @_;
    my $scope = $self->{scope} = $args->{scope} // Carp::croak('scope is required');
    $self->{query_string} = _uri_bytes($scope->{query_string} // '');
    my ($path, $root_path, $raw_path) = @{$scope}{qw(path root_path raw_path)};
    $self->{path} = $path;
    $self->{raw_path} = $self->prepare_raw_path($path, $root_path, $raw_path);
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
    my $full_path = $root_path . $path;
    my $bytes = Encode::encode('UTF-8', $full_path, Encode::FB_CROAK);
    $bytes =~ s{([^A-Za-z0-9\-._~/])}{sprintf('%%%02X', ord $1)}ge;
    return $bytes;
}

sub _uri_bytes {
    my ($value) = @_;
    return Encode::encode('UTF-8', $value) if utf8::is_utf8($value) && $value =~ /[^\x00-\xFF]/;
    return $value;
}

sub _escape_unsafe_bytes {
    my $value = _uri_bytes($_[0]);
    $value =~ s{([^A-Za-z0-9\-._~!\$&'()*+,;=:\@/?%])}{sprintf('%%%02X', ord $1)}ge;
    return $value;
}

sub prepare_request_uri {
    my ($self, $raw_path, $query) = @_;
    return undef unless defined $raw_path;
    my $target = _escape_unsafe_bytes($raw_path);
    $target =~ s{\?}{%3F}g;
    $target =~ s{\A/{2,}}{/};
    $target .= '?' . _escape_unsafe_bytes($query) if length $query;
    return $target;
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
    my $flags = ($opts{strict} ? Encode::FB_CROAK : Encode::FB_DEFAULT) | Encode::LEAVE_SRC;
    my @pairs;
    for my $part (split /[&;]/, $query) {
        next unless length $part;
        my ($key, $value) = split /=/, $part, 2;
        for my $component ($key, $value) {
            $component //= '';
            $component =~ tr/+/ /;
            $component =~ s/%([0-9a-fA-F]{2})/chr hex $1/eg;
            push @pairs, $opts{raw} ? $component : Encode::decode('UTF-8', $component, $flags);
        }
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

Keeps the scope for this request. Subclasses inherit the L<Class::Tiny>
constructor and can declare additional named arguments.

=head2 scope

Returns the original PAGI scope hash reference.

=head2 connection

Returns the server's C<pagi.connection> object for this request. For
example, C<< $conn->connection->is_connected >> reads its current state.
See L<PAGI::Spec::Www/Connection State>.

=head2 transport

Returns the server's C<pagi.transport> object, or C<undef> when the server
does not provide one. A transport can report how many bytes are waiting
to be written to the client:

    my $transport = $conn->transport;
    my $queued = defined $transport ? $transport->buffered_amount : undef;

See L<PAGI::Spec::Www/Transport Flow Control>.

=head2 path

The decoded path within the application. A request for
C</shop/orders/a%2Fb> under a C</shop> mount has path C</orders/a/b>.
The reader raises C<this scope has no path> if the scope omitted it.

=head2 raw_path

The full path bytes as received, including the mount prefix and the
original percent escapes. In the example above this is C</shop/orders/a%2Fb>.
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

=head2 path_params

    my $captures = $conn->path_params;

Returns the current route's capture hashref from C<< $scope->{path_params} >>.
A router can install or replace it after the connection is constructed.
Each lookup sees the latest match on that scope. Before a router supplies
captures, the reader returns an empty hashref. Pass C<< strict => 1 >> to
require the router to have supplied a hashref, even an empty one.

=head2 path_param

    my $id = $conn->path_param('id');
    my $tab = $conn->path_param('tab', strict => 0);

Looks up one name through C<path_params>. By default a missing name raises
an error listing the available names. With C<< strict => 0 >> a missing
name returns C<undef>. Values are returned exactly as the router supplied
them. A framework that stores captures on its own match object can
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
when the request has no query string. If a hand-built scope supplies a
character outside the byte range, the string is encoded as UTF-8 first.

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

=head2 _default_path_param_strict_opt

Returns the default strictness for C<path_param>. A subclass can return
C<0> here to make missing named captures optional by default. An explicit
C<strict> argument takes precedence.

=head2 prepare($args)

C<BUILD> calls C<prepare> once with the constructor arguments as a hashref.
The base implementation keeps the required scope and captures its query
string and decoded path. It calls C<prepare_raw_path> and passes that
result to C<prepare_request_uri>. It then calls C<prepare_headers>, C<prepare_cookies> and
C<prepare_query_params> in order, storing each return value for its reader.
If a subclass needs a constructor argument in one of those hooks, set up
that argument before calling C<< $self->SUPER::prepare($args) >>.

=head2 prepare_raw_path($path, $root_path, $raw_path)

Receives the three scope values, each possibly C<undef>. Return the full
encoded path bytes, or C<undef> if there is no path source.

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

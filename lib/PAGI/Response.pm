package PAGI::Response;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Future::AsyncAwait;
use PAGI::Response::Head;
use PAGI::Utils ();
use Class::Tiny;   # new, BUILDARGS and BUILD; the fields are this class's own

# A response is immutable: built once, from what you give it, and only
# read after that, except that cookies can be added. Everything, the
# headers included, is worked out here, once; nothing it's worked out
# from can change after, so nothing derived can go stale.
sub BUILD {
    my ($self, $args) = @_;
    $self->prepare($args);
}

# The constructor's arguments, made into the response's fields: one step
# per argument. Each step returns its value and prepare keeps it; a step
# that depends on others is given their values, never left to read fields
# another step may not have set yet. A subclass with arguments of its own
# extends this, or the step for the argument it adds to.
sub prepare {
    my ($self, $args) = @_;
    Carp::croak('filename must be a string, not a reference') if ref $args->{filename};
    Carp::croak('filename contains a control character')
        if defined $args->{filename} && $args->{filename} =~ /[\x00-\x1F\x7F]/;
    my $status   = $self->{status}   = $self->prepare_status($args);
    my $body     = $self->{body}     = $self->prepare_body($args);
    my $type     = $self->{content_type}
                 = $self->prepare_content_type($args, status => $status, body => $body);
    $self->{headers} = $self->prepare_headers($args,
        status => $status, body => $body, content_type => $type);
    return;
}

# The status: yours, else 200.
sub prepare_status {
    my ($self, $args) = @_;
    return $args->{status} // 200;
}

# The body, made once from the content: here, the content as given, and no
# content is an empty body. A format overrides this. Whether a body is
# bytes is checked where every send is, by the server (and
# PAGI::Test::Client), not here.
sub prepare_body {
    my ($self, $args) = @_;
    return $args->{content} // '';
}

# The type you gave, undef included; else the class's default, on every
# status: a 204 or 304 sends what it's given, and the server drops what it
# can't carry.
sub prepare_content_type {
    my ($self, $args, %prepared) = @_;
    return $args->{content_type} if exists $args->{content_type};
    return $self->default_content_type // PAGI::Utils::media_type_for($args->{filename});
}

# The headers the start sends, worked out once from what the other steps
# prepared: yours, copied (so changing your list later changes nothing)
# with each name lowercased (names are bytes, so tr changes ASCII letters
# only), then the body's length and the type unless you gave them. No
# length on a status that has no body (RFC 9110), nor without a body.
sub prepare_headers {
    my ($self, $args, %prepared) = @_;
    my @headers = map { my $name = $_->[0]; $name =~ tr/A-Z/a-z/; [$name, $_->[1]] } @{ $args->{headers} // [] };
    my %has = map { $_->[0] => 1 } @headers;
    # Each derived field is noted as it is added, so a class's own headers
    # fill only what is still missing; a field you repeated (Set-Cookie)
    # is as you gave it.
    push @headers, ['content-length', length $prepared{body}]
        if defined $prepared{body} && !_without_content($prepared{status}) && !$has{'content-length'}++;
    push @headers, ['content-type', $prepared{content_type}]
        if defined $prepared{content_type} && !$has{'content-type'}++;
    for my $header ($self->own_headers($args, %prepared)) {
        next if $has{ $header->[0] }++;
        push @headers, $header;
    }
    push @headers, ['content-disposition', PAGI::Utils::content_disposition($args->{inline} ? 'inline' : 'attachment', $args->{filename})]
        if !$has{'content-disposition'} && (defined $args->{filename} || $args->{inline});
    return \@headers;
}

# The headers the class works out for itself when the response is built, a
# redirect's Location say, as [name, value] pairs: prepare_headers adds
# each where you gave none of its name. None here.
sub own_headers { return () }

# The getters. Given a value, each croaks: nothing about a response changes.

sub status {
    my $self = shift;
    _immutable('status') if @_;
    return $self->{status};
}

# Not only the headers you gave: those, normalized (names lowercased), plus
# the ones worked out for you (Content-Length, Content-Type), then any
# cookies set. This is what the start sends. The response's own list, as a
# Moose 'ro' attribute returns it: don't change it; set_cookie adds to it.
sub headers {
    my $self = shift;
    _immutable('headers') if @_;
    return $self->{headers};
}

# Always false here: a buffered body is known before the start goes out, so
# what a trailer would carry goes in a header. A streaming subclass sets it.
sub has_trailers {
    my $self = shift;
    _immutable('has_trailers') if @_;
    return $self->{has_trailers};
}

sub body {
    my $self = shift;
    _immutable('body') if @_;
    return $self->{body};
}

sub content_type {
    my $self = shift;
    _immutable('content_type') if @_;
    return $self->{content_type};
}

sub _immutable {
    my ($name) = @_;
    Carp::croak("response is immutable: \$response->$name can't be set; build a new response");
}

# Cookies are the one thing added after a response is built. A Set-Cookie
# header is worked out from nothing else, and nothing is worked out from
# it, so adding one leaves nothing stale. The start sends the headers as
# they are when it goes out, so add cookies before you serve the response.
sub set_cookie {
    my ($self, $name, $value, %attributes) = @_;
    push @{ $self->{headers} }, ['set-cookie', _set_cookie($name, $value, %attributes)];
    return $self;
}

# The cookie, emptied and expired. Given the attributes it was set with,
# the same path and domain, the browser removes the one it has.
sub delete_cookie {
    my ($self, $name, %attributes) = @_;
    return $self->set_cookie($name, '', %attributes, max_age => 0, expires => 0);
}

my %ATTRIBUTE = map { $_ => 1 } qw(path domain expires max_age samesite secure httponly partitioned);

# A Set-Cookie header's value. Each field is checked on its own (RFC 6265),
# and a bad one croaks with the fix rather than having it made for you, so
# what you set is what's sent. An attribute name not in the list croaks: a
# misspelled flag (http_only) would otherwise go unsent, and a header
# without it is still valid, so nothing later notices. The value is raw:
# encode it yourself. The path is / unless you give one, and undef sends
# none.
sub _set_cookie {
    my ($name, $value, %attributes) = @_;
    Carp::croak("unknown cookie attribute '$_': use one of " . join(', ', sort keys %ATTRIBUTE))
        for grep { !$ATTRIBUTE{$_} } sort keys %attributes;
    my %cookie = (path => '/', %attributes);
    Carp::croak('a cookie needs a name') unless defined $name && length $name;
    Carp::croak("cookie name contains '$1': a name is an RFC 6265 token")
        if $name =~ /([^!#\$%&'*+\-.^_`|~0-9A-Za-z])/;
    Carp::croak('cookie value must be a string, not ' . (defined $value ? 'a ' . ref($value) . ' reference' : 'undef'))
        if !defined $value || ref $value;
    Carp::croak("cookie value contains '$1', which browsers can't carry: encode it first (Base64 or URI::Escape)")
        if $value =~ /([^\x21\x23-\x2B\x2D-\x3A\x3C-\x5B\x5D-\x7E])/;
    my $bytes = length($name) + length($value);
    Carp::croak("cookie $name is $bytes bytes of name and value: browsers ignore one over 4096") if $bytes > 4096;
    # No ; and no control character: either would end or break the header.
    # An epoch expires is a number, so only a date string can fail this.
    for my $attribute (qw(path domain expires)) {
        Carp::croak("cookie $attribute can't contain ';' or a control character")
            if defined $cookie{$attribute} && $cookie{$attribute} =~ /[;\x00-\x1F\x7F]/;
    }
    Carp::croak('max_age must be a whole number of seconds')
        if defined $cookie{max_age} && $cookie{max_age} !~ /\A-?\d+\z/;
    Carp::croak('samesite must be lax, strict or none')
        if defined $cookie{samesite} && $cookie{samesite} !~ /\A(?:lax|strict|none)\z/i;

    my @parts = ("$name=$value");
    push @parts, "Path=$cookie{path}"                      if defined $cookie{path};
    push @parts, "Domain=$cookie{domain}"                  if defined $cookie{domain};
    push @parts, 'Expires=' . _date($cookie{expires})      if defined $cookie{expires};
    push @parts, "Max-Age=$cookie{max_age}"                if defined $cookie{max_age};
    push @parts, 'SameSite=' . ucfirst lc $cookie{samesite} if defined $cookie{samesite};
    push @parts, 'Secure'      if $cookie{secure};
    push @parts, 'HttpOnly'    if $cookie{httponly};
    push @parts, 'Partitioned' if $cookie{partitioned};
    return join '; ', @parts;
}

my @DAY   = qw(Sun Mon Tue Wed Thu Fri Sat);
my @MONTH = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);

# An epoch number, a fraction (Time::HiRes::time) or before 1970 included,
# as an HTTP date (RFC 9110 5.6.7) to the whole second; a string is yours,
# as given.
sub _date {
    my ($expires) = @_;
    return $expires unless $expires =~ /\A-?\d+(?:\.\d+)?\z/;
    my ($sec, $min, $hour, $mday, $mon, $year, $wday) = gmtime $expires;
    return sprintf '%s, %02d %s %04d %02d:%02d:%02d GMT',
        $DAY[$wday], $mday, $MONTH[$mon], $year + 1900, $hour, $min, $sec;
}

# 204 and 304 responses cannot contain content (RFC 9110 6.4.1), so the
# length of the content given isn't theirs to declare: a 204 MUST NOT carry
# one, and a 304's would be its 200's.
sub _without_content {
    my ($status) = @_;
    # As strings: a status that isn't a number is the send's to refuse, not
    # ours to warn about.
    return $status eq '204' || $status eq '304';
}

# The class's type: none here, as Starlette's Response has no media_type. A
# format sets its own.
sub default_content_type { return undef }

# Serving the response. This request gets a head of its own, the status and
# a copy of the headers (a middleware may edit it); start looks at the
# request, adjusts the head, and returns what sends the body. The start is
# sent from the head, by send_start, just before the first body event, so
# a body that fails before it sends anything has sent nothing. With nothing
# to send the body, or when it sent no event, the start goes with an empty
# body.
async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $head = PAGI::Response::Head->new(status => $self->status, headers => $self->headers);
    my $sender = $self->start($head, $scope);
    my $started;
    if ($sender) {
        # An event once the start has gone. Awaited, not chained with then:
        # a start that is cancelled must fail the send, not leave it waiting.
        my $after_start = async sub {
            my ($event) = @_;
            await $started;
            await $send->($event);
            return;
        };
        await $sender->(sub {
            my ($event) = @_;
            return $send->($event) if $started && $started->is_done;
            $started //= $self->send_start($send, $head);
            return $after_start->($event);
        });
        return if $started;
    }
    await $self->send_start($send, $head);
    await $send->({ type => 'http.response.body', body => '', more => 0 });
    return;
}

# What this request gets: the head is its status and headers, to adjust
# (a file's length and validators, a 304), and what is returned sends the
# body events, given a $send; or undef, for no body. Here: send_body, and
# the head as it was built. A class whose body depends on the request, or
# is written as it is made, overrides this.
sub start {
    my ($self, $head, $scope) = @_;
    return sub { $self->send_body($_[0]) };
}

# The start, from this request's head. Every start a response sends goes
# through here, once.
sub send_start {
    my ($self, $send, $head) = @_;
    return $send->($head->event);
}

# The body of a response that has it in hand: one event, the last.
sub send_body {
    my ($self, $send) = @_;
    return $send->({ type => 'http.response.body', body => $self->body, more => 0 });
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Response - An HTTP response, and the base for every other kind

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Response;

    open my $fh, '<:raw', 'logo.png' or die "Can't read logo.png: $!\n";
    my $logo  = PAGI::Response->new(content => do { local $/; <$fh> }, content_type => 'image/png');
    my $empty = PAGI::Response->new(status => 204);   # each is an application: serve it, or call it from yours

=head1 INHERITANCE

    PAGI::Response
      PAGI::App
        Class::Tiny::Object

C<to_app> comes from L<PAGI::App>, and C<new> from L<Class::Tiny>.

=head1 DESCRIPTION

A PAGI application that is a whole HTTP response. You build it with a
status, headers and content, and when it's called it sends them: the start,
then the body. Hand one to a server as the application, or await its
C<call> from your own application to answer a request with it.

It's also the base class for responses of a particular kind.
L<PAGI::Response::Text> and L<PAGI::Response::JSON> are subclasses that
make the body from characters or data and give it a type; a format of your
own is a subclass too (see L</COOKBOOK>), and one that takes arguments of
its own extends C<prepare> or one of its steps. F<examples/response/subclass.pl>
has a subclass for each place one plugs in. Use C<PAGI::Response> itself for
bytes, or for a response with no body.

A response is worked out once, when you build it: the status, the headers,
the body and its length. After that it can't be changed, except to add
cookies; to send something different, build a new one. Build one for each
request, in the handler that answers it.

=head1 CONSTRUCTOR ARGUMENTS

    PAGI::Response->new(content => $content, %args);

=over 4

=item content

What to send, given by name. It's made into the body once, by
C<prepare_body>, and kept as C<body>. Here it must already be bytes: a string with a
character above 0xFF, or a reference, fails when it's sent, as the PAGI
spec has a server refuse it (L<PAGI::Test::Client> refuses it too, so your
tests see it). With none, or C<undef>, the body is empty.

Always give it by name. Content on its own, C<< new('abc') >>, dies with
Class::Tiny's odd-number-of-arguments error. A reference on its own is
worse: Class::Tiny takes a lone hash reference as the arguments, not the
content, so nothing tells you it went wrong:

    PAGI::Response::JSON->new(content => { hello => 'world' });   # {"hello":"world"}
    PAGI::Response::JSON->new({ hello => 'world' });              # null: hello isn't an argument

=item status

The status code. Defaults to 200.

=item headers

Your headers, as the PAGI spec writes them: C<[[name, value], ...]>, values
as bytes. They're copied, with each name lowercased (ASCII letters only,
since names are bytes). A C<content-type> or C<content-length> you give is
the one sent.

=item content_type

The Content-Type, when C<headers> has none. Defaults to the class's
C<default_content_type>, which is none here, on every status; a class with
none takes the type C<filename>'s extension names. One you give is sent as
given: no charset is added, and C<undef> sends none.

=item filename, inline

C<filename> is the name a browser saves the response under: sends
C<Content-Disposition: attachment; filename="...">, or
C<filename*=UTF-8''...> for a name that isn't printable ASCII (RFC 6266,
RFC 8187). C<inline> sends C<Content-Disposition: inline>, with the
filename if you gave one. A Content-Disposition in C<headers> is sent
instead. They work on every response class.

=back

=head1 METHODS

=head2 status, headers, content_type, has_trailers, body

    my $status = $response->status;

What the response was built with: C<content_type> is the one you gave,
else the class's default; C<has_trailers> is always false, since a
buffered body is known before the start goes out and what a trailer would
carry goes in a header. They only read: given a value, each croaks, since a
response can't be changed (see L</DESCRIPTION>).

C<body> is the content made into bytes, here and in the classes that make
it from content. On a L<PAGI::Response::Stream> it's the code you gave,
which writes the body when the response is served. Code that looks at
responses it didn't build checks C<< $response->isa('PAGI::Response::Stream') >>
before treating C<body> as bytes.

C<headers> is not only the headers you set: it's those, normalized (each
name lowercased), plus the ones worked out for you, the Content-Length and
the Content-Type. It's the list the start sends, as
C<[[name, value], ...]>. It's the response's own list, as a Moose C<ro>
attribute returns it: don't change what's in it. L</set_cookie> adds to it.

=head2 set_cookie

    $response->set_cookie($name, $value, %attributes);

    PAGI::Response->new(status => 303, headers => [['location', '/']])
        ->set_cookie(session => $id, max_age => 86400, httponly => 1, secure => 1);

Adds a Set-Cookie header, after the others, and returns the response, so
calls chain. Each call adds one; the same name set twice is sent twice. Add
cookies before you serve the response: the start sends the headers as they
are when it goes out.

The name is an RFC 6265 token (letters, digits and C<!#$%&'*+-.^_`|~>). The
value is sent as given, so it must be cookie-octets: no space, C<">, C<,>,
C<;>, C<\>, control character or non-ASCII byte. Browsers end a value at
C<;>, and other readers split on C<,> or strip quotes, so only these read
back unchanged through every client. We don't encode anything else for
you; L</"In a cookie"> says why, and what to do with text. A name and value
over 4096 bytes together croak: browsers ignore the cookie (RFC 6265bis
5.6).

The attributes, each written only if you give it:

=over 4

=item path

Defaults to C</>, the only default. Without a Path, a browser keeps the
cookie for the directory of the page that set it (RFC 6265 5.1.4), so a
session set by C</account/login> would be sent only under C</account/>.
C<undef> sends no Path.

=item domain

=item expires

An epoch number, sent as an HTTP date to the whole second (C<time + 3600>
for an hour from now, from C<Time::HiRes> too), or a date string, sent as
given.

=item max_age

Seconds, a whole number.

=item samesite

C<lax>, C<strict> or C<none>, any case; sent capitalized.

=item secure, httponly, partitioned

True to send the flag.

=back

Any other attribute name croaks, so a misspelling such as C<http_only> or
C<max-age> can't send a cookie without the flag you meant. A path, domain
or expires string with a C<;> or a control character croaks, as does a bad
C<max_age> or C<samesite>. Each croaks with what to
fix, from the line that set the cookie; nothing is fixed for you. What
browsers require of attributes together is yours to get right, and a
browser drops a cookie that gets it wrong: a C<__Secure-> or C<__Host->
name needs C<secure>, and C<__Host-> also the path C</> and no domain;
C<< samesite => 'none' >> and C<partitioned> need C<secure>.

=head2 delete_cookie

    $response->delete_cookie($name, %attributes);

Adds the Set-Cookie header that removes a cookie: this name, emptied, with
C<< max_age => 0 >> and an expiry in 1970, and returns the response. A
browser removes a cookie only when the name, path and domain match, so give
it the attributes you set the cookie with. One hash used for both keeps
them the same:

    my %session = (path => '/app', httponly => 1, secure => 1);
    $response->set_cookie(session => $id, %session);    # logging in
    $response->delete_cookie('session', %session);      # logging out

=head2 call

    await $response->call($scope, $receive, $send);

The response as a PAGI application; C<to_app> returns a code reference that
calls it. It builds a L<PAGI::Response::Head> for this request, the status
and a copy of C<headers>, and asks C<start> for what sends the body. The
start is sent from the head (C<send_start>) just before the first body
event, and the body follows once the start's send has succeeded: here as
one event, the last (C<send_body>). When there is nothing to send the
body, or it sent no event, the start goes with an empty body. On a 204 or
304 the body is sent as it is, and the server discards it.

Every class is served this way: none overrides C<call>.

It awaits each send, as any application does: it fails with a send's error
when one fails (no body is sent if the start failed), and is done once the
body has gone.

A client that disconnects doesn't make C<call> fail: under the PAGI spec, a
send to a connection that has closed succeeds and does nothing. So C<call>
being done means the response was handed to the server, not that the client
has it. Whether the client is still there is the connection's to say
(C<< $scope->{'pagi.connection'} >>; see L<PAGI::Spec::Www>).

=head2 start

    my $sender = $response->start($head, $scope);

What this request gets. C<$head> is its L<PAGI::Response::Head>: the
status, a copy of C<headers> (so changing it changes only this request),
and whether trailers follow. C<start> may adjust it, adding what only a
request can tell or changing the status, and returns code that sends the
body events, given a C<$send> and returning a Future; or C<undef> when
there is no body to send. It never sends the start: C<call> does, before
the first body event.

Here it leaves the head as it was built and returns code that calls
C<send_body>. L<PAGI::Response::File> overrides it (a file's length and
validators, 304, 206, 416) and so does L<PAGI::Response::Stream> (the body
run with a writer). A format that answers conditional requests does the
same:

    sub start ($self, $head, $scope) {
        $head->add('etag', $self->etag);
        return $self->SUPER::start($head, $scope) unless $self->client_has_it($scope);
        $head->status(304);
        $head->remove('content-length');
        return undef;
    }

=head2 send_start

    await $response->send_start($send, $head);

Sends the start, from this request's head. Every start a response sends
goes through here, once, whatever the class and whatever the status
C<start> left in the head. It returns the send's Future.

=head2 send_body

    await $response->send_body($send);

The body of a response that has it in hand, as one event, the last. It
returns the send's Future. It is what C<start> returns here, so it sends
the body of every class that doesn't override C<start>; a file and a
stream have no body in hand, and don't call it. The start goes just
before its event. A subclass that wants to do something around the body's
send, log it or time it say, wraps this:

    sub send_body ($self, $send) {
        my $started = time;
        return $self->SUPER::send_body($send)->on_done(sub { say 'body sent in ', time - $started, 's' });
    }

=head2 prepare

    sub prepare ($self, $args) { ... }

Makes the constructor's arguments into the response's fields, once, when
you build it (C<BUILD> calls it with the arguments by name), one step per
argument, in this order: C<prepare_status>, C<prepare_body>,
C<prepare_content_type>, and C<prepare_headers> last. Each step returns
its value, and C<prepare> keeps it. A step that depends on others is given
their values, after the arguments, as name/value pairs, so it never reads
a field another step may not have set yet.

A subclass with arguments of its own extends the step for the argument it
adds to, calling the class it inherits from first and returning the
value:

    sub prepare_headers ($self, $args, %prepared) {
        my $headers = $self->SUPER::prepare_headers($args, %prepared);
        push @$headers, ['location', $args->{location}];
        return $headers;
    }

=head2 prepare_status

    my $status = $response->prepare_status($args);

The status you gave, else 200. Extend it for another default.

=head2 prepare_body

    my $body = $response->prepare_body($args);

The body, made from C<content> once, when you build the response. Here,
C<undef> or no content is an empty body, and bytes are kept as they are.
Override it for a format of your own, returning bytes: encode text first,
or use L<PAGI::Response::Text>.

=head2 prepare_content_type

    my $type = $response->prepare_content_type($args, status => $status, body => $body);

The C<content_type> you gave, C<undef> included; else the class's
C<default_content_type>, on every status; else the type C<filename>'s
extension names. The status and body are given for a subclass that decides
from them.

=head2 prepare_headers

    my $headers = $response->prepare_headers($args,
        status => $status, body => $body, content_type => $type);

The headers the start sends, worked out once from what the other steps
prepared: your C<headers>, copied, with each name lowercased (ASCII
letters only), then the Content-Length unless you gave one (none without a
body, or on 204 and 304, which have no body), then the Content-Type unless
you gave one, then the class's C<own_headers> where you gave none of that
name, then the Content-Disposition from C<filename> and C<inline>, unless
you gave one.

=head2 own_headers

    sub own_headers ($self, $args, %prepared) { return (['location', $url]) }

The headers the class works out for itself when the response is built, as
C<[name, value]> pairs with lowercase names: C<prepare_headers> adds each
where there is none of its name yet, neither yours nor the Content-Length
and Content-Type it worked out, so yours is the one sent and no field is
sent twice. None here.
L<PAGI::Response::Redirect>'s Location and
L<PAGI::Response::Filehandle>'s Content-Length are added this way.

=head2 default_content_type

    my $type = $response->default_content_type;

The class's type, used when you give none. Here it's C<undef>: no
Content-Type is sent. It takes no arguments. Override it for a format of
your own; a type that depends on the content is decided in
C<prepare_content_type>.

=head1 UTF-8

A response sends bytes. Text is characters, so somewhere it has to become
bytes, and we don't do that behind your back.

=head2 In the body

C<PAGI::Response> sends its content as given, so give it bytes. For text,
encode it yourself, or use L<PAGI::Response::Text>, which takes characters,
encodes them as UTF-8 and says so in its type:

    use utf8;
    use Encode ();

    PAGI::Response->new(content => Encode::encode('UTF-8', "Hello, 🌍!\n"),
        content_type => 'text/plain; charset=utf-8');
    PAGI::Response::Text->new(content => "Hello, 🌍!\n");   # the same response

For text in another charset, see L</"Text in another charset">.

=head2 In a cookie

We don't encode cookie values. A value is sent exactly as you give it, so it
must be cookie-octets (see L</set_cookie>): ASCII, with no space, C<">,
C<,>, C<;> or C<\>. Anything else croaks and tells you to encode it first.

Why not encode it for you? Because a cookie has more than one reader, and
they all have to agree on how it was encoded. Your application reads it
back; JavaScript in your page may read it from C<document.cookie>; another
service on your domain may read it too. There are several common encodings
(percent-escaping, Base64, quoting) and they aren't interchangeable. If we
picked one quietly, every one of those readers would have to know our
choice, and a value written by any other code would read back wrong. So the
choice is yours, made in your code where you can see it. A framework that
wants to encode for you can add that on top.

For text, encode it to UTF-8 bytes, then escape the bytes into
cookie-octets; to read it, undo both, in the other order. Percent-escaping
is readable, and JavaScript's C<decodeURIComponent> reads it:

    use utf8;
    use Encode ();
    use URI::Escape qw(uri_escape_utf8 uri_unescape);

    $response->set_cookie(username => uri_escape_utf8('Zoë 🌍'));
    # Set-Cookie: username=Zo%C3%AB%20%F0%9F%8C%8D; Path=/

    my $username = Encode::decode('UTF-8', uri_unescape($value));   # 'Zoë 🌍'

where C<$value> is the cookie's value as the request sent it.

For data rather than text, URL-safe Base64 is shorter, and every character
of it is a cookie-octet. L<MIME::Base64> comes with Perl, and C<encode_json>
already gives UTF-8 bytes:

    use JSON::MaybeXS qw(encode_json decode_json);
    use MIME::Base64 qw(encode_base64url decode_base64url);

    $response->set_cookie(prefs => encode_base64url(encode_json({ theme => 'dark' })));

    my $prefs = decode_json(decode_base64url($value));   # { theme => 'dark' }

See F<examples/response/cookie.pl> for a whole application that does this.

=head1 COOKBOOK

=head2 A format of your own

Override C<prepare_body> to say how your content becomes bytes, and give
the class a type. The body is made when you build the response, so a bad
value fails there, not halfway through a request.

If your content is text in UTF-8, subclass L<PAGI::Response::Text>
instead: it does the encoding and the charset for you (see
L<PAGI::Response::Text/SUBCLASSING>). Subclass C<PAGI::Response> when the
bytes are yours to make, as they are for text in another charset.

=head2 Text in another charset

L<PAGI::Response::Text> is UTF-8 all the way through. For another encoding,
subclass C<PAGI::Response>, which adds no charset: encode in
C<prepare_body>, and name the charset in the type, so the two agree:

    use v5.40;
    use utf8;

    package Latin1 {
        use v5.40;
        use parent 'PAGI::Response';
        use Encode ();

        sub default_content_type { 'text/plain; charset=iso-8859-1' }

        # A character Latin-1 can't hold croaks, rather than going out as '?'.
        sub prepare_body ($self, $args) {
            return Encode::encode('iso-8859-1', $args->{content} // '', Encode::FB_CROAK | Encode::LEAVE_SRC);
        }
    }

    my $hello = Latin1->new(content => "Grüße\n");   # 6 bytes, one for each character

=head2 A redirect

Use L<PAGI::Response::Redirect>. A redirect is only a 3xx status and a
Location, but the Location has to be percent-encoded as UTF-8, and that is
surprisingly easy to get wrong; the class explains how, and does it.

=head1 SEE ALSO

L<PAGI::App>, L<PAGI::Spec::Www>

=cut

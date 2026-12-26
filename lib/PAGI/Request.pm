package PAGI::Request;

use v5.24;
use warnings;
use parent 'PAGI::HTTPConnection';
use Carp ();
use Encode ();
use Future ();
use Future::AsyncAwait;
use Hash::MultiValue ();
use PAGI::Utils ();
use PAGI::Exception::RequestBody ();

sub prepare {
    my ($self, $args) = @_;
    Carp::croak('PAGI::Request requires an HTTP scope')
        unless defined $args->{scope} && ($args->{scope}{type} // '') eq 'http';
    $self->SUPER::prepare($args);
    $self->{receive} = $args->{receive};
    Carp::croak('PAGI::Request requires a receive coderef') unless ref($self->receive) eq 'CODE';
    return;
}

sub method { return $_[0]->scope->{method} }
sub receive { return $_[0]{receive} }

sub not_modified {
    my ($self, @validators) = @_;
    my $method = $self->method // '';
    return 0 unless $method eq 'GET' || $method eq 'HEAD';
    return $self->headers->not_modified(@validators);
}

sub preferred_type {
    my ($self, @offers) = @_;
    return $self->headers->preferred_type(@offers);
}

sub accepts {
    my ($self, $offer) = @_;
    return defined $self->preferred_type($offer);
}

sub preferred_language {
    my ($self, @offers) = @_;
    return $self->headers->preferred_language(@offers);
}

sub preferred_encoding {
    my ($self, @offers) = @_;
    return $self->headers->preferred_encoding(@offers);
}

sub is_json {
    my ($self) = @_;
    my $type = $self->headers->content_type // '';
    return $type eq 'application/json' || $type =~ m{\Aapplication/[^*]+\+json\z};
}

sub is_form {
    my ($self) = @_;
    my $type = $self->headers->content_type // '';
    return $type eq 'application/x-www-form-urlencoded' || $type eq 'multipart/form-data';
}

sub is_multipart {
    my ($self) = @_;
    return ($self->headers->content_type // '') eq 'multipart/form-data';
}

sub body_stream {
    my ($self) = @_;
    Carp::croak('Request body already claimed') if $self->{_body_claimed};
    require PAGI::Request::BodyStream;
    my $reader = PAGI::Request::BodyStream->new(receive => $self->receive);
    $self->{_body_claimed} = 1;
    return $reader;
}

sub multipart_stream {
    require PAGI::Request::MultipartStream;
    return PAGI::Request::MultipartStream->new(@_);
}

sub body {
    my ($self, %opts) = @_;
    return Future->call(sub {
        my $size = PAGI::Utils::_handle_read_size($opts{read_size});
        return $self->{_body} //= $self->_read_body_bytes($size);
    });
}

async sub _read_body_bytes {
    my ($self, $size) = @_;
    my $fh = await $self->body_handle;
    return PAGI::Utils::_read_handle_bytes($fh, $size);
}

sub body_handle {
    my ($self) = @_;
    return $self->{_body_handle} //= Future->call(sub {
        return $self->store_body($self->body_stream, undef);
    });
}

async sub store_body {
    my ($self, $reader, $part) = @_;
    my $bytes = '';
    while (defined(my $chunk = await $reader->next_chunk)) {
        $bytes .= $chunk;
    }
    open my $fh, '<:raw', \$bytes or die "open request body: $!";
    return $fh;
}

async sub form_params {
    my ($self, %opts) = @_;
    my $raw = delete $opts{raw};
    my $strict = delete $opts{strict};
    my $limit = delete $opts{max_fields} // 1000;
    Carp::croak('Unknown options to form_params: ' . join(', ', sort keys %opts)) if %opts;
    my $mode = $raw ? 'raw' : $strict ? 'strict' : 'text';
    my $type = $self->headers->content_type // '';
    if ($type eq 'multipart/form-data') {
        my $form = await $self->_multipart_form;
        my $fields = $form->{fields};
        _too_many_fields($limit) if @$fields / 2 > $limit;
        return $self->{_form}{$mode} //= _multipart_fields($fields, $mode);
    }
    PAGI::Exception::RequestBody->throw(
        status_code => 415, reason => 'unsupported_media_type',
        client_message => 'Expected an application/x-www-form-urlencoded or multipart/form-data body.',
    ) unless $type eq 'application/x-www-form-urlencoded';

    my $bytes = await $self->body;
    my $entry = $self->{_form}{$mode} //= _parse_form($bytes, $mode, $limit);
    _too_many_fields($limit) if $entry->{count} > $limit;
    return $entry->{form};
}

sub _multipart_form {
    my ($self) = @_;
    return $self->{_multipart} //= $self->_collect_multipart;
}

async sub _collect_multipart {
    my ($self) = @_;
    require PAGI::Request::Upload;
    my $parts = $self->multipart_stream;
    my @fields;
    my $uploads = Hash::MultiValue->new;
    while (my $part = await $parts->next) {
        my $name = $part->name;
        next unless defined $name;
        if ($part->is_file) {
            my $fh = await $self->store_body($part, $part);
            my $upload = PAGI::Request::Upload->new(
                filename => $part->filename, content_type => $part->content_type, headers => $part->headers,
                size => $part->size, fh => $fh,
            );
            $uploads->add(Encode::decode('UTF-8', $name), $upload);
        } else {
            my $bytes = '';
            while (defined(my $chunk = await $part->next_chunk)) { $bytes .= $chunk }
            push @fields, $name, $bytes;
        }
    }
    return { fields => \@fields, uploads => $uploads };
}

sub _multipart_fields {
    my ($fields, $mode) = @_;
    return Hash::MultiValue->new(@$fields) if $mode eq 'raw';
    my $flags = $mode eq 'strict' ? Encode::FB_CROAK : Encode::FB_DEFAULT;
    my $form = eval {
        Hash::MultiValue->new(map { Encode::decode('UTF-8', $_, $flags | Encode::LEAVE_SRC) } @$fields);
    };
    PAGI::Exception::RequestBody->throw(
        status_code => 400, reason => 'invalid_encoding',
        client_message => 'The form is not valid UTF-8.', cause => $@,
    ) unless defined $form;
    return $form;
}

async sub uploads {
    my ($self) = @_;
    return Hash::MultiValue->new unless $self->is_multipart;
    my $form = await $self->_multipart_form;
    return $form->{uploads};
}

async sub upload {
    my ($self, $name) = @_;
    my $uploads = await $self->uploads;
    return $uploads->get($name);
}

sub _too_many_fields {
    my ($limit) = @_;
    PAGI::Exception::RequestBody->throw(
        status_code => 413, reason => 'too_many_fields',
        client_message => "Form exceeds the $limit-field limit.",
    );
}

sub _parse_form {
    my ($bytes, $mode, $limit) = @_;
    my @pairs;
    my $count = 0;
    while ($bytes =~ /([^&]+)/g) {
        _too_many_fields($limit) if ++$count > $limit;
        my ($key, $value) = split /=/, $1, 2;
        my @pair = eval { map { PAGI::Utils::_decode_url_component($_, $mode) } ($key, $value) };
        PAGI::Exception::RequestBody->throw(
            status_code => 400, reason => 'invalid_encoding',
            client_message => 'The form is not valid UTF-8.', cause => $@,
        ) if $@;
        push @pairs, @pair;
    }
    return {form => Hash::MultiValue->new(@pairs), count => $count};
}

async sub form_param {
    my ($self, $name, @opts) = @_;
    my $form = await $self->form_params(@opts);
    return $form->get($name);
}

async sub text {
    my ($self, %opts) = @_;
    my $strict = delete $opts{strict};
    Carp::croak('Unknown options to text: ' . join(', ', sort keys %opts)) if %opts;
    my $bytes = await $self->body;
    my $params = $self->headers->content_type_parameters // {};
    my $charset = $params->{charset} // 'UTF-8';
    my $encoding = Encode::find_encoding($charset)
        or PAGI::Exception::RequestBody->throw(
            status_code => 415, reason => 'unsupported_charset',
            client_message => 'The request body charset is not supported.',
        );
    # Encode's utf8 codec also accepts non-Unicode code points.
    $encoding = Encode::find_encoding('UTF-8') if $encoding->name eq 'utf8';
    my $flags = $strict ? Encode::FB_CROAK : Encode::FB_DEFAULT;
    my $text = eval { $encoding->decode($bytes, $flags | Encode::LEAVE_SRC) };
    PAGI::Exception::RequestBody->throw(
        status_code => 400, reason => 'invalid_encoding',
        client_message => "The request body is not valid $charset.", cause => $@,
    ) if $@;
    return $text;
}

async sub json {
    my ($self, %opts) = @_;
    my $bytes = await $self->body;
    my $decoder = $opts{decoder} // $self->json_decoder;
    my $value;
    my $ok = eval { $value = $decoder->decode($bytes); 1 };
    PAGI::Exception::RequestBody->throw(
        status_code => 400, reason => 'invalid_json',
        client_message => 'The request body is not valid JSON.', cause => $@,
    ) unless $ok;
    return $value;
}

sub json_decoder {
    my ($self) = @_;
    return $self->{json_decoder} //= $self->default_json_decoder;
}

sub default_json_decoder {
    require JSON::MaybeXS;
    return JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Request - Read an HTTP request body as bytes or as a stream

=head1 SYNOPSIS

    use v5.40;
    use Future::AsyncAwait;
    use PAGI::Request;
    use PAGI::Response;

    my $echo = async sub ($scope, $receive, $send) {
        my $req = PAGI::Request->new(scope => $scope, receive => $receive);
        my $bytes = await $req->body;
        await PAGI::Response->new(content => $bytes, content_type => 'application/octet-stream')
            ->call($scope, $receive, $send);
    };

=head1 DESCRIPTION

PAGI::Request extends L<PAGI::HTTPConnection> with access to the body of
an HTTP request. Give it the scope and receive callback from your PAGI
application. You can inspect headers, cookies and query parameters before
reading any bytes from the client.

Use L</body> for the complete byte string, L</text> for decoded characters,
L</json> for decoded JSON, or
L</form_params> and L</upload> for submitted fields and files. To process
data as it arrives, see L</CHOOSING A BODY READER>.

Request collects bodies and uploads in memory by default, with no byte cap.
For routes that accept client uploads, we recommend wrapping the route or
application in L<PAGI::Middleware::BodyLimit>. Choose C<max_bytes> for
the largest submission the route should accept.

=head1 CHOOSING A BODY READER

If the client posts a CSV as the entire body, L</body_stream> yields the CSV
bytes. If the client sends the same CSV as a file field in a form,
L</multipart_stream> yields the parts in order. Find the file by name, then
read its CSV bytes with C<< $part->next_chunk >>. Reading the multipart
submission with C<body_stream> would include its boundaries and headers.

A route that accepts either packaging can check L</is_multipart> before
claiming the stream. For ordinary forms that fit within the collection
limits, L</form_params> gives you the fields and L</upload> gives you a
named file. L</is_form> recognizes both form encodings. The two stream
readers consume the same input, so choose one per request. See
F<examples/request/multipart-stream.pl> for a route that chooses by media type.

=head1 METHODS

=head2 new(scope => $scope, receive => $receive)

Requires a scope with C<< type => 'http' >> and the PAGI C<receive>
callback. Construction and metadata access leave the receive channel
untouched. For code that has only a scope and needs metadata such as
headers, query parameters, or the URI, use L<PAGI::HTTPConnection>.

=head2 method

The method supplied by the server, such as C<POST>, or C<undef> if absent.

=head2 not_modified

    my $same = $req->not_modified(etag => '"menu-7"');

For GET and HEAD, compare the request with the current C<etag> or
C<last_modified> value, or both, using L<PAGI::Headers/not_modified>.
Returns false for other methods. The application decides what to send.

Check access and choose the representation first. If you already know
its revision, you can return a 304 before loading the data. See
L<PAGI::Middleware::ConditionalGet/Skip the database query>.

=head2 accepts

    my $can_send_json = $req->accepts('application/json');

True if the client accepts this response media type. The request body
can be JSON while the client prefers an HTML reply. Use L</is_json> to
check the input and L</preferred_type> to choose among several replies.

=head2 preferred_type

    my $type = $req->preferred_type('text/html; charset=utf-8', 'application/json');

Returns the best match for Accept exactly as you offered it, or C<undef>
when nothing matches. List concrete media types in server preference
order. A missing Accept field selects the first offer. The application
decides whether to send a 406 or use a fallback.

Both methods leave the body untouched. C<accepts> calls C<preferred_type>
with a single offer, so overriding C<preferred_type> changes both. See
L<PAGI::Headers/preferred_type> for the matching rules.

=head2 preferred_language

    my $language = $req->preferred_language('en', 'fr-CA');

Choose a translation using Accept-Language. With these offers, C<fr>
selects C<fr-CA> and C<en-GB> falls back to C<en>. A request for
C<fr-FR> alone matches neither offer. You get C<undef> and can choose
a fallback or return 406.
See L<PAGI::Headers/preferred_language>.

=head2 preferred_encoding

    my $coding = $req->preferred_encoding('br', 'gzip', 'identity');

Choose among available versions of the response using Accept-Encoding.
Use C<identity> for the original bytes. A result of C<undef> means
none of your offers matched. This method selects a content coding.
It neither compresses bytes nor chooses a character set. See
L<PAGI::Headers/preferred_encoding>.

=head2 is_json

    if ($req->is_json) {
        my $order = await $req->json;
        ...
    }

True for C<application/json> and application subtypes with a C<+json>
suffix, such as C<application/problem+json>. Checks the declared
Content-Type without reading the body. A missing, malformed, or repeated
Content-Type returns false.

=head2 is_form

True for C<application/x-www-form-urlencoded> and C<multipart/form-data>.
The check uses the normalized Content-Type header and leaves the body
available. A missing, malformed, or repeated Content-Type returns false.

=head2 is_multipart

True for C<multipart/form-data>, including when the header has parameters.
A multipart form also satisfies L</is_form>. This tests the declared media
type only. L</multipart_stream> checks the boundary when you open the reader.

=head2 receive

    my $receive = $req->receive;

Returns the original PAGI receive callback. Reading the accessor leaves
input untouched. Calling the callback
consumes raw events from the same channel as C<body> and C<body_stream>.
Choose one reader per request. Code using the callback directly handles
C<http.request> and the clean C<http.disconnect> event itself. An abnormal
end fails the receive Future. For an example of wrapping the callback,
see L<PAGI::Middleware::BodyLimit>.

=head2 body

    my $bytes = await $req->body;

Returns the complete HTTP request body as a byte string in memory. By
default, Request also buffers incoming chunks in memory. A subclass can
override L</store_body> to collect them in a temporary file.
Calling C<body> then reads the file into a string. Use L</body_handle>
to read directly from the file.

You can call C<body> and L</body_handle> repeatedly on the same request,
in either order. The request collects the incoming bytes once. Each call
to C<body> returns the same Future for the complete byte string, even
while the first read is pending or after it has failed.
Cancelling that Future cancels the shared read.

    my $bytes = await $req->body(read_size => 32 * 1024);

C<read_size> is the positive number of bytes to request per read from the
stored handle (default 128 KiB). The first call that materializes the body
chooses the size. Later calls share its result, including when C<text>, C<json>, or
URL-encoded C<form_params> requested the bytes first.

Use L<PAGI::Middleware::BodyLimit> to cap incoming bytes. The server may
also impose its own limit before the application runs.

The result contains the bytes from each request event in order. A final
request event with zero total bytes gives the empty string. An interrupted
receive fails the read with C<pagi.disconnected>, even before the first
byte. If a clean response ends the scope before the final request event,
the read fails with C<Incomplete HTTP body>.

=head2 body_handle

    my $fh = await $req->body_handle;

Returns the request's seekable filehandle once the complete body has
arrived, positioned at byte zero. Every call returns the same handle and
shares its cursor. Seek back to the start to read it again. Leave the
handle open and treat its contents as read-only while using the request.
C<body> and C<json> preserve your position.

C<body_handle>, C<body>, and C<json> share one collection. By default it is
in memory with no byte cap. Apply L<PAGI::Middleware::BodyLimit> to bound it.
Cancelling a pending buffered read stops the outstanding receive. Other
callers awaiting the upload also finish with an error or cancellation.
With tempfile storage, a handle-only consumer reads directly from the file.
Asking for C<body> or C<json> materializes the bytes in memory.

=head2 store_body

Request calls this hook once for a whole buffered body (C<$part> is
undefined), or once per named multipart file (C<$part> is the live part).
The default collects the bytes in a scalar and opens a read-only handle
on it.

An override reads raw chunks with C<< await $reader->next_chunk >> through
C<undef> at EOF. Return a Future for a raw, readable, seekable handle
at byte zero once all writes succeed. If writes are asynchronous, await
each write before pulling again. Release partial output on failure or
cancellation. See L</Buffer uploads in temporary files>.

=head2 form_params

    my $form = await $req->form_params(max_fields => 10);
    my @tags = $form->get_all('tag');

Reads C<application/x-www-form-urlencoded> or C<multipart/form-data> fields
into a L<Hash::MultiValue>,
preserving field order and repeated names. Query parameters are available
separately through C<query_params>. A missing, malformed, or unsupported Content-Type
fails with 415 before reading the body.

For URL-encoded forms, an ampersand separates fields. An empty segment is skipped. A bare field
name has an empty value. Names and values are percent-decoded, with a literal
plus read as a space, then decoded as UTF-8 with replacement. Pass
C<< strict => 1 >> to fail on invalid UTF-8 (400), or C<< raw => 1 >> for
the percent-decoded bytes. Raw mode takes precedence when both are set.

Pass a nonnegative integer as C<max_fields> to limit the number of submitted
pairs. The default is 1,000. Repeated names count separately. Zero accepts
a form with no fields.
Each call enforces its limit, even when the collection is already cached.
Exceeding it fails with 413 (C<too_many_fields>).

Multipart field names and values use the same UTF-8 modes. Plus and
percent characters are literal. File parts are available through L</uploads>.
C<max_fields> counts named, non-file parts only.

The request caches a successful view for each decoding mode. The
URL-encoded reader uses L</body>. Form collection defaults to memory with no
byte cap. Apply L<PAGI::Middleware::BodyLimit> to bound it. The original
bytes remain available in either call order, and L</body_handle> keeps
its position. See F<examples/request/form.pl>.

=head2 form_param

    my $name = await $req->form_param('name', max_fields => 10);

Returns the last value for that name, or C<undef> when it is absent.
Accepts the same options as L</form_params>. C<max_fields> applies to
the whole form.

=head2 text

    my $comment = await $req->text;
    my $label   = await $req->text(strict => 1);

Decodes the buffered L</body> into a Perl character string using the
charset from Content-Type, or UTF-8 by default. With UTF-8, malformed
input becomes U+FFFD. Pass C<< strict => 1 >> to have a decoding error
raise L<PAGI::Exception::RequestBody> (400, C<invalid_encoding>). An
unknown charset raises the same exception with 415, C<unsupported_charset>.

Each call decodes the original bytes, so you can retry with a different
C<strict> setting. F<examples/request/text.pl> accepts plain text and
vendor JSON on the same route.

=head2 json

    my $order = await $req->json;

Decodes the buffered UTF-8 bytes as JSON when called, whatever the
Content-Type. An endpoint that requires a particular media type can check
L</is_json> before reading. A JSON C<null> succeeds with C<undef>.
Malformed JSON, including an empty document, fails with
L<PAGI::Exception::RequestBody> (400, C<invalid_json>). Errors from
C<body>, including disconnects and size limits, propagate to the caller.
C<body> still holds the original bytes.

Pass C<decoder> to choose the decoder for one call. For example, a route
can set a nesting limit on an already constructed request.

    use JSON::MaybeXS ();

    my $decoder = JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1, max_depth => 32);
    my $order = await $req->json(decoder => $decoder);

Each call decodes the shared body bytes. Calls without C<decoder> use
the request's L</json_decoder>.

=head2 json_decoder

Returns the request's default decoder and reuses it on subsequent calls.
A decoder's C<decode($bytes)> method takes UTF-8 octets, returns a Perl
value, and throws if it cannot decode the document. The exception is
available as the C<cause> of the C<invalid_json> error.

=head2 default_json_decoder

Called when the request first needs its default decoder. The default builds
a L<JSON::MaybeXS> decoder for UTF-8 bytes and accepts any JSON value.
Override this method to set a framework-wide default.

    package Orders::Request {
        use parent 'PAGI::Request';
        use JSON::PP ();

        sub default_json_decoder {
            return JSON::PP->new->utf8->allow_nonref->max_depth(32);
        }
    }

=head2 uploads

    my $uploads = await $req->uploads;
    my @photos = $uploads->get_all('photo');

C<uploads> returns a L<Hash::MultiValue> of L<PAGI::Request::Upload> objects
in wire order.
Names use UTF-8 replacement decoding. An empty filename still identifies a
file. On other media types, C<uploads> returns an empty collection and
leaves the body available.

Multipart fields and uploads share a single read through the final HTTP
event. You can ask for either first. Collection claims the body stream.
A disconnect, cancellation, or storage failure ends collection for all
waiting callers. See F<examples/request/profile-upload.pl>.

=head3 Multipart limits

Uploads use memory by default and have no request-level byte cap. Apply
L<PAGI::Middleware::BodyLimit> to count the entire incoming body, including
part headers and boundaries. Collection
accepts up to 1,000 parts. Every part counts, including unnamed parts
that the collector skips.

C<< form_params(max_fields => N) >> limits the named text fields in that
call's view of the completed form. Repeated names count separately. A
field-limit or strict decoding error leaves the collected uploads available.

Use C<< multipart_stream(max_parts => N) >> when a route needs to set its
own part limit or enforce file counts and byte limits as data arrives.
The live reader lets you count files as they begin and bytes as you read
each chunk. See L</multipart_stream>.

=head2 upload

    my $avatar = await $req->upload('avatar');

Returns the last uploaded file under this name, or C<undef>. Repeated
lookups return the same Upload object. Use L</uploads> for every match.

=head2 multipart_stream

    my $parts = $req->multipart_stream(max_parts => 2);
    while (defined(my $part = await $parts->next)) {
        next unless $part->is_file;
        while (defined(my $bytes = await $part->next_chunk)) {
            $digest->add($bytes);
        }
    }

Returns a L<PAGI::Request::MultipartStream> for a multipart/form-data upload.
C<< await $parts->next >> yields a L<PAGI::Request::Part> or C<undef> at EOF.
The method checks the media type and boundary before claiming L</body_stream>.
A successful call claims the input and returns the live reader. Keep it
for subsequent pulls. A second call to C<multipart_stream> or C<body_stream>
dies because the input is already claimed. The first C<next> reads the
first input.

Pass C<max_parts> to limit how many parts the reader accepts. Supply a
nonnegative integer. The default is 1,000. Zero permits an empty body.
If a receive takes the count over the limit, the pending C<next> or
C<next_chunk> fails with 413 (C<too_many_parts>), even on the first pull.
See F<examples/request/multipart-stream.pl>.

=head2 body_stream

Use C<body_stream> when you want to read and process the entire request
body yourself, one chunk at a time. For a multipart upload, those bytes
include the boundaries and each part's headers and content. Use
L</multipart_stream> when you want to stream each part separately.

    my $stream = $req->body_stream;
    while (defined(my $chunk = await $stream->next_chunk)) {
        $digest->add($chunk);
    }

Creates a L<PAGI::Request::BodyStream> on the first call. Only C<next_chunk>
reads input. It resolves to bytes, or C<undef> once the complete body has
been delivered. An interrupted stream fails with the same exception as L</body>.

Calling C<body_stream> claims the live input. A second C<body_stream>
call dies, and subsequent C<body> or C<body_handle> calls return failed
Futures. If C<body> or C<body_handle> starts buffering first, those two
methods share the buffered body and a later C<body_stream> call dies.

Pass the claimed reader to a custom parser to let it pull chunks at its own pace. A parser can enforce a limit appropriate
to its format, such as a maximum record size for an NDJSON import. See
F<examples/request/ndjson.pl>.
See the L<PAGI::Request::BodyStream/COOKBOOK> for a consumer that writes each chunk to an async sink.

=head2 Detecting an interrupted upload

Normally, just await the read. An interruption stops the handler at the
failed read. If you keep a record of interrupted uploads, you can log the
reason and pass the failure to the caller.

    use v5.40;
    use Future;
    use Future::AsyncAwait;

    async sub read_upload ($req) {
        return await $req->body->catch(
            'pagi.disconnected' => sub ($message, $category, $reason, @details) {
                warn "Upload interrupted ($reason)\n";
                return Future->fail($message, $category, $reason, @details);
            },
        );
    }

The caller still sees the failure and can roll back. Other errors pass
through. When streaming, commit a staged upload only after C<next_chunk>
reaches EOF. See F<examples/request/digest.pl> for a simple read loop.

Once the final body event arrives, the upload is complete. To observe a
later abnormal close while handling the response, register a callback
with C<< $req->connection->on_disconnect(sub ($reason, $detail) { ... }) >>.

=head1 COOKBOOK

=head2 Offer HTML and JSON

Ask once, before doing the work to render either reply. A client that
accepts both formats can still prefer one over the other.

    use v5.40;
    use PAGI::Response::HTML;
    use PAGI::Response::JSON;
    use PAGI::Response::Text;

    sub get ($self, $req) {
        my $type = $req->preferred_type('text/html; charset=utf-8', 'application/json');
        my @vary = (headers => [vary => 'Accept']);

        return PAGI::Response::Text->new(status => 406, content => 'Not Acceptable', @vary)
            unless defined $type;

        my $count = 2;
        return PAGI::Response::JSON->new(content => { count => $count }, @vary)
            if $type eq 'application/json';

        return PAGI::Response::HTML->new(content => "<p>$count notes</p>", @vary);
    }

To serve a default page even when the client requested another format,
replace the 406 branch with C<< $type //= 'text/html; charset=utf-8' >>.
The endpoint makes that choice. See F<examples/request/content-negotiation.pl>.

Include C<Vary: Accept> on every reply that depends on Accept, including
the 406. If other fields already affect caching, add Accept to the list
before building the response.

    my @headers = (['vary', 'Origin']);
    PAGI::Utils::merge_vary(\@headers, 'Accept');

=head2 Serve a translated response

Offer the translations you have for the selected format. This example
defaults to English when none match. C<Content-Language> identifies
the translation, and C<Vary> tells caches which request field mattered.

    use v5.40;
    use utf8;
    use PAGI::Response::Text;

    sub get ($self, $req) {
        my $language = $req->preferred_language('en', 'fr-CA') // 'en';
        return PAGI::Response::Text->new(
            headers => ['Content-Language' => $language, Vary => 'Accept-Language'],
            content => $language eq 'fr-CA' ? "Bon appétit !\n" : "Enjoy your meal!\n",
        );
    }

F<examples/request/language.pl> shows the other policy, returning 406
on a miss. It leaves compression to L<PAGI::Middleware::GZip>, which
adds C<Accept-Encoding> to C<Vary> alongside C<Accept-Language>.
If you serve precompressed files yourself, select from the codings
available for that file and include C<Accept-Encoding> in C<Vary>.

=head2 Inspect a request in middleware

To log an HTTP request's media type, read the scope with
L<PAGI::HTTPConnection> and pass the receive callback through:

    my $log_type = async sub ($scope, $receive, $send) {
        if ($scope->{type} eq 'http') {
            my $conn = PAGI::HTTPConnection->new(scope => $scope);
            my $type = $conn->headers->content_type // '(unspecified)';
            warn "Request Content-Type: $type\n";
        }
        await $app->($scope, $receive, $send);
    };

To inspect the incoming bytes, wrap C<$receive> and pass that wrapper
downstream. L<PAGI::Middleware::BodyLimit> counts bytes as the endpoint
requests events. See F<examples/middleware/body-limit.pl>.

Construct the Request in the endpoint with the receive callback it was
given. Pass that Request to helpers that read the body. A second Request
over the same scope cannot replay consumed events, and a Request cached
by an outer middleware would still hold its earlier receive callback.

=head2 Buffer uploads in temporary files

To keep large uploads on disk, override C<store_body> in your Request
subclass. Each call creates one temporary file and writes chunks as they
arrive. Callers can then pass the shared handle to a digest or file-copy
routine. The filesystem operations run synchronously.

    package Upload::Request;
    use parent 'PAGI::Request';
    use Future::AsyncAwait;
    use File::Temp ();

    async sub store_body {
        my ($self, $reader, $part) = @_;
        my $fh = File::Temp->new;
        binmode($fh, ':raw') or die "binmode upload: $!";
        while (defined(my $chunk = await $reader->next_chunk)) {
            local $\;
            print {$fh} $chunk or die "write upload: $!";
        }
        seek($fh, 0, 0) or die "rewind upload: $!";
        return $fh;
    }

For a policy that puts only multipart files on disk, add this before
creating the temporary file:

    return await $self->SUPER::store_body($reader, $part) unless defined $part;

The last reference to the L<File::Temp> handle keeps the file alive.
F<examples/request/body-handle.pl> hashes a whole upload, rewinds the
handle, and copies it to its destination.

=cut

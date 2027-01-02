# Porting handlers from 0.002002

## Sessions on the rebuild branch

Replace `session($req)` with `PAGI::Session->from($req)`. Build state and
store objects directly. The middleware still uses a cookie named
`pagi_session` and warns once when defaulting to process memory.
Pass `cookie_name` and `cookie_options` to `State::Cookie` and the secret
for encrypted records to `Store::Cookie`. The middleware rejects unknown
options.

```perl
use PAGI::Middleware::Session;
use PAGI::Middleware::Session::Store::Memory;
use PAGI::Middleware::Session::State::Header;

my $sessions = PAGI::Middleware::Session->new(
    store => PAGI::Middleware::Session::Store::Memory->new,
    state => PAGI::Middleware::Session::State::Header->new(
        header_name => 'X-Session-ID',
    ),
);
```

Omit `state` for cookies. Header now sends the value back to the client,
including replacements on rotation and an empty field on logout. Use a
dedicated field. Regex extraction and the callback state are omitted.
For a custom transport implement `extract`, `inject` and `clear`.

Memory is per instance. Share a store explicitly between middleware
instances. Store reads must return independent records including nested
values. For a server-side store, `delete` must return a Future resolving
to 1 when it removed a live record and 0 when the record was already
gone. A late rotation then fails instead of undoing a logout.

A new visitor has no ID until the first save. Writes after HTTP
response start and on WebSocket or SSE connections raise an error through
the helper. Failed requests before start and 5xx responses save nothing.
See the [session lifecycle](lib/PAGI/Middleware/Session.pm).

## Authentication on the rebuild branch

If you used the authentication helpers on `main`, replace `auth($req)`
with `PAGI::Auth->from($req)`. The same method accepts a raw scope, an
HTTP connection, a WebSocket or an SSE connection. A missing `pagi.auth`
result means the middleware is missing or misconfigured.

```perl
my $auth = PAGI::Auth->from($req);
return challenge($auth->failure) unless $auth->is_authenticated;
return forbidden() unless $auth->has_all_scopes('notes:read', 'notes:write');
```

In a backend, replace `auth_result(...)` with
`PAGI::Auth->authenticated(user => $user, scopes => \@grants)` and
`unauth_result(...)` with `PAGI::Auth->anonymous`. A guest defaults to
`undef`. Pass `user => $guest` if both kinds of user should answer methods
like `display_name`. Check `$auth->is_authenticated` even when you supply
a guest. Normal applications never need `new`. Direct construction for
tests or special initialization requires an explicit `is_authenticated`
of `0` or `1`.

Read grants on the result with `scopes`, `has_scope`, `has_all_scopes`
and `has_any_scope`. The constructor and `scopes` copy the list. The old
`credentials` object held the grants. Now `credentials` is optional
application data, such as a verified token record. Keep it private.

Pass an object with an `authenticate($conn)` method to
`PAGI::Middleware::Authentication`. If your existing backend implements
that method, pass it directly as `backend => $backend`. No base class is
required. Bare callbacks are no longer accepted. Wrap one at setup time.

```perl
use PAGI::Auth::Backend;

my $auth = PAGI::Middleware::Authentication->new(
    backend => PAGI::Auth::Backend->from_code($verify),
);
```

The method or callback receives an HTTP connection and returns one
`PAGI::Auth` result directly or via a Future. For a rejected credential,
supply your own `failure` value to `anonymous`. A handler decides when
to challenge. Exceptions and failed Futures propagate. Wrap Authentication
with ErrorHandler if it should answer HTTP exceptions raised by the backend.

Move `$conn->bearer_token` to `$conn->headers->bearer_token`.
The old `my ($user, $pass) = $conn->basic_auth` returned a pair.
Now `$conn->headers->basic_auth` returns an object or `undef`.

The `raise_on_error` option is gone. To handle malformed credentials
separately, use `authorization` with the scheme your backend accepts.

```perl
my $field = $conn->headers->authorization('Basic');
return PAGI::Auth->anonymous(failure => 'invalid_request') if $field->is_malformed;
return PAGI::Auth->anonymous unless $field->has_credentials;
return verify_password($field->username, $field->password);
```

Replace the exported `www_authenticate(...)` with
`PAGI::Headers->www_authenticate(...)`. The [Notes app](examples/auth-notes/README.md)
shows the full flow. JWT verification, token exchange and on-behalf-of
flows stay in application code.

## Mounting a PSGI application

Pass your existing coderef to `PAGI::App::WrapPSGI->new(psgi_app => $app)`.
The [example](examples/app/psgi-bridge.pl) mounts it under `/legacy` next
to a native health check. The adapter expects HTTP and runs synchronously
in the worker. Use BodyLimit to cap buffered uploads.

**Check header names in clients and proxies.** WrapPSGI skips request
headers whose names contain an underscore when building the PSGI environment.
For example, `X_User` and `X-User` would both map to `HTTP_X_USER`. Only
`X-User` reaches the PSGI app, even if the client sends `X_User` alone.
Change the client or proxy to send `X-User`. Your PSGI code can keep reading
`$env->{HTTP_X_USER}`. The original PAGI request headers and the app's
response headers are unaffected by this rule.

Repeated ordinary request fields now reach PSGI in order, joined with a
comma and a space. Previous versions kept only the last value. Multiple
Set-Cookie response fields remain separate.

The PSGI environment describes the body in `psgi.input`. PAGI already
removes chunk framing, so WrapPSGI omits `HTTP_TRANSFER_ENCODING` and
fills in a missing `CONTENT_LENGTH` for nonempty bodies. This lets form
parsers read chunked uploads and HTTP/2 requests without a length.

Return an array of byte strings or a handle with `getline` and `close` in
the body slot. Replace any pull coderef in that slot. Middleware can now
see multiple body events where it used to see one. WrapPSGI takes over
closing a handle when you hand it off.

Top-level response callbacks still work. Respond and close any writer
before returning. The adapter buffers writes in memory until then.
A missing response or an unclosed writer now raises an error before
headers are sent. Earlier versions could finish silently or send a partial
response as a success.

## Proxy trust, hosts and redirects

Install ReverseProxy, TrustedHosts and HTTPSRedirect explicitly, in that
order when using all three. Each works on its own. The
[runnable example](examples/middleware/behind-proxy.pl) shows how to keep
a health check reachable over HTTP without skipping the Host check.

* **ReverseProxy** requires a nonempty `trusted_proxies` array. List
  loopback explicitly if needed. Remove `trust_all`. Use IP addresses,
  CIDR networks or an absolute Unix listener path with restricted access.
  IPv4 and IPv4-mapped IPv6 are distinct. The last trusted proxy must set
  or strip `X-Forwarded-For` and `X-Forwarded-Proto`.
* The client is now the first untrusted address walking right to left
  through X-Forwarded-For, or the leftmost address if all are trusted.
  The forwarded client port is zero (unknown). The original pair, if
  present, is in `pagi.original_client`. X-Real-IP has no effect.
  Use a single `http` or `https` value for X-Forwarded-Proto. WebSockets
  see `ws` or `wss`.
* **Pass the public authority in Host**, including any explicit port.
  ReverseProxy no longer rewrites it from forwarded host or port fields.
  The listener in `server` and the header list stay unchanged.
* **TrustedHosts** checks HTTP, SSE and WebSocket requests. Remove
  `allow_empty`. Supply a nonempty `hosts` array. List `example.com`,
  `example.com:80` and `example.com:443` separately to admit all three.
  A leading `*.` matches one or more labels and the port must still
  match. Applications can call `PAGI::Headers->valid_host_from($pairs)`
  for the original, syntactically valid Host or `undef`.
* **HTTPSRedirect** now uses 307 instead of the default 301, including
  before an SSE stream starts. A client following it keeps the method.
  Remove `redirect_code`. Location drops ports 80 and 443 and keeps
  other explicit ports. Missing or invalid Host yields a 400 even when
  `server` is present. Enforce allowed hosts first. Point WebSocket
  clients directly at `wss`.
* Replace `exclude` with a route or exact path check. Move `hsts` and
  `hsts_max_age` to SecurityHeaders. The old enabled policy with its
  default age becomes `strict_transport_security => 'max-age=31536000; includeSubDomains'`.

Previously a refusal handler could take a Request.

```perl
use v5.40;
use PAGI::Response qw(response);

my $refuse = sub ($request) {
    return response('JSON', {error => 'Bad Request'}, status => 400);
};
```

Now pass a callback returning a response to any of the three middleware.
If you used a fixed response object, return it from the callback.

```perl
use v5.40;
use PAGI::Response::JSON;

my $refuse = sub ($scope, $reason) {
    return PAGI::Response::JSON->new(
        status  => 400,
        content => {error => $reason},
    );
};
```

ReverseProxy reports `invalid_client` or `invalid_scheme`. TrustedHosts
reports `invalid_host`. HTTPSRedirect reports `invalid_host` or
`invalid_target`. The scope can contain rejected input. Return `undef`
or omit the callback for the plain text 400 `Bad Request`. Subclasses
can override `bad_request($scope, $reason)`.

## HTTP test client Host defaults

A request with `headers => {Host => 'shop.test'}` used to contain both
`testserver` and `shop.test`. HTTP now uses `testserver` only when neither
the request nor the client supplies Host. Request headers still replace
client defaults. To test a duplicate, supply both fields explicitly.

    $client->get('/', headers => [['Host', 'testserver'], ['Host', 'shop.test']]);

## When an exception cannot print itself

If you used to catch a failure from an exception's string overload,
look at the original exception instead. For example, a database error
can now appear in the log as

    503 Service Unavailable (cause: [unprintable Local::DatabaseError])

The default HTTP body is still `Service Unavailable`. The buffered test
client warns once and returns the response. Read `$response->exception`
for the HTTP exception and `$response->exception->cause` for the database
error. With `raise_app_exceptions` enabled, the client throws the original
exception without formatting a warning.

The same marker can appear in callback warnings and in the disconnect
detail when an application failure ends an open WebSocket or SSE scope.
An exception after a clean close leaves the disconnect detail undefined.
A failed callback no longer stops the remaining notifications when its
exception cannot print.
If work and cleanup fail independently, `with_cleanup` warns about cleanup
and preserves the work failure.

If a startup hook throws an unprintable exception, `PAGI::Lifespan`
now sends `lifespan.startup.failed` after cleanup. A server in auto
mode stops startup. Previously the missing signal could let the worker
start without the resources it needed.

The test client also honors explicit startup and shutdown failures when
the message is empty or `"0"`. An empty message gets a phase-specific
error. With Future::PP, auto mode could previously start the application
after a failed startup with either message.

Only the conversion to text is protected. The handling of failures in
your warning handlers and loggers is unchanged.

## Health check reports

[PAGI::App::Healthcheck](lib/PAGI/App/Healthcheck.pm) still runs every
check and sends HTTP 503 if any fail. Monitors that read
`checks.<name>.message` should use `checks.<name>.status` instead.
Each entry now contains only its status, even for an HTTP exception
with a public message.

    {"db":{"status":"error"},"worker":{"status":"ok"}}

Return false for an expected readiness failure. If a check throws or
its Future fails, Healthcheck now rethrows the first exception in name
order after sending the report. The server can log it on every poll.
The reference server closes the HTTP/1.1 connection after the rethrow.

Code awaiting the application can now see a failed Future after a
complete 503. The buffered test client warns and stores the exception
in `$response->exception`. With `raise_app_exceptions` enabled, it throws
the exception instead.

## Handling a failed error response

If a renderer, fallback or send fails, [ErrorHandler](lib/PAGI/Middleware/ErrorHandler.pm)
and [ServerError](lib/PAGI/Middleware/ServerError.pm) now pass that failure
to the caller directly. Code that matched the combined diagnostic should
inspect the exception itself. A renderer that needs the original application
error in its logs can record it before building the response.

A successful 5xx response or a disconnect while sending it still leaves
the caller with the original application error.

## Reading a configured header name

[RequestId](lib/PAGI/Middleware/RequestId.pm) and
[Runtime](lib/PAGI/Middleware/Runtime.pm) accept mixed-case field names.
Compare the result of `header` with the lowercase spelling. For example,
after `new(header => 'X-Trace-ID')`, both `$mw->header` and
`$mw->header('X-Trace-ID')` return `x-trace-id`. Response field names
were already lowercase. Request ID values keep their original bytes.

If a subclass overrides `header`, return a lowercase name from that
method. Both middleware use the returned name directly. For example,
change a subclass default of `'X-Elapsed'` to `'x-elapsed'`.

## Sharing a stash with middleware

In 0.002002, `PAGI::Stash->new($req)` created the hash on first use.
If the router had already copied the scope, a logger outside the router
could miss the handler's writes. Install [Stash](lib/PAGI/Middleware/Stash.pm)
before both layers.

```perl
use PAGI::Middleware::Stash;
use PAGI::Utils qw(with_middleware);

my $app = with_middleware($routes, PAGI::Middleware::Stash->new, OrderLog->new);
```

The constructor and the optional `stash($req)` helper now die if the hash
is missing. A framework can supply `'pagi.stash' => {}` itself. Use the
plain hash in `$scope->{'pagi.stash'}` for enumeration or slicing.
`get_many` reads required values in order and dies on a missing key.
For tests, replace `PAGI::Stash->from_data($data)` with
`PAGI::Stash->new({ 'pagi.stash' => $data })`.

## Showing a maintenance page

[Maintenance](lib/PAGI/Middleware/Maintenance.pm) now sends a plain text
503 by default. To serve HTML, replace `body` and `content_type` with a
`response` that sets its own status.

```perl
use PAGI::Middleware::Maintenance;
use PAGI::Response::HTML;

my $app = PAGI::Middleware::Maintenance->new(
    enabled  => 1,
    response => PAGI::Response::HTML->new(status => 503, content => $html),
)->wrap($shop);
```

## Choosing a response media type

Use the media types you serve in both the offer list and the comparison.
For example, replace `preferred_type('html', 'json')` and `eq 'json'` with

```perl
my $type = $req->preferred_type('text/html; charset=utf-8', 'application/json');
return not_acceptable() unless defined $type;
return render_json() if $type eq 'application/json';
return render_html();
```

Replace `$req->accepts('text/*')` with
`defined $req->preferred_type('text/html', 'text/plain')` if those are
the two formats you serve. Shortcuts and wildcard offers are skipped.
Wildcards in the client's Accept field still work. A specific rejection
such as `text/html;q=0` takes precedence over `*/*`.

Frameworks that used `PAGI::Request::Negotiate` for selection can call
`$headers->preferred_type(@offers)` directly on [PAGI::Headers](lib/PAGI/Headers.pm).
Include `Accept` in `Vary` when it affects the reply.

## WebSocket and SSE handlers

| Previously | Where the operation belongs |
|---|---|
| WebSocket or SSE `on_close` / `on(close => ...)` used to log connection end | Register `$socket->connection->on_end(sub { ... })`. The callback receives the PAGI reason and detail. On WebSockets, read the peer’s close code and reason from the connection. |
| `PAGI::App::WebSocket::Echo` provided a server for testing clients | Run [the echo example](examples/websocket/echo.pl). It echoes text and bytes, and the text command `bye` closes the connection. For custom `on_connect` or `on_disconnect` callbacks, subclass [PAGI::App::Endpoint::WebSocket](lib/PAGI/App/Endpoint/WebSocket.pm) and implement the async hooks. |
| WebSocket or SSE `try_send*` and `on_error` handled optional notifications | Await the corresponding `send*` method and catch errors where you decide how to handle them. For broadcasts, [wait for all subscribers](lib/PAGI/SSE.pm) before reporting failures. |
| A WebSocket close hook returned a Future to release a resource | Implement async `on_disconnect($ws, $code)` on `PAGI::App::Endpoint::WebSocket`. Dispatch awaits it on peer disconnect, local close, and handler failure after acceptance. |
| A class-based SSE subscription needs async cleanup | Subclass `PAGI::App::Endpoint::SSE`, start explicitly in an overridden `on_connect`, and release the subscription in async `on_disconnect($sse, $reason, $detail)`. |
| A passive SSE subscription needs to stay alive until the client leaves | After a successful start, await `$sse->connection->end_future`, then await the unsubscribe operation in the application call. |

For example, a 0.002002 WebSocket handler could register its subscription cleanup inline:

    $ws->on_close(sub { $subscriptions->unsubscribe_socket($ws) });

On a `PAGI::App::Endpoint::WebSocket` subclass, move that work into the async method that ends the visit. Its first hook argument is the current `PAGI::WebSocket`. A mounted instance is shared, so keep the registry on the instance and look up each visit by socket:

    async sub on_disconnect ($self, $ws, $code) {
        await $self->subscriptions->unsubscribe_socket($ws);
    }

Frameworks that run their own dispatch should await cleanup on both success and error, outside the connection-bound work. A handler that throws while the peer is still connected can release its resources immediately. A framework that previously relied on a trailing `await $ws->finished` or `await $sse->finished` must join the cleanup and sends it starts. Waiting for transport end alone does not wait for that work.

## Sending SSE data

Call `await $sse->start` once before sending events. Replace
`$sse->send($text)` with `$sse->send_text($text)`. Use `send_text` for
objects that stringify to text, too.

In 0.002002, `send_event` encoded a reference as JSON automatically.

    await $sse->send_event(event => 'token', id => 'm1', data => { word => 'PAGI' });

Pass the value to `send_json` and keep the event name and ID alongside it.

    await $sse->send_json({ word => 'PAGI' }, event => 'token', id => 'm1');

If you replay saved events with `$sse->send_event(%$event)`, keep that
call when `data` already contains characters. Sending serialized JSON
through `send_json` again would quote the whole record.

Frameworks that pass metadata to `send_json` should require a Tools
release that supports those arguments. Version 0.002002 accepts the
extra arguments silently and drops the metadata.

Move a subclass override of `send` to `send_event($self, %fields)`.
Text, JSON and piped items now reach that method with `data` already
prepared. Return `$self->SUPER::send_event(%fields)` to forward the
event and preserve the send Future. See [PAGI::SSE](lib/PAGI/SSE.pm)
for a subclass that supplies a default event name.

## Streaming responses since 0.002002

Use an async sub or return a Future directly for a stream body callback,
`produce`, optional `close`, `next_chunk` and `next_item`. An array reference
still works as `items`. An async sub does not make blocking I/O nonblocking.

Move resource setup into a request-local producer's `produce($writer)`
when possible. A conditional response can bypass the producer entirely.
Join every write before returning, including when one fails. Release
the resources you acquired in `close($outcome)`. This can run before
production if the peer already left. Check `$writer->is_connected`
before starting another expensive operation. Always await the write.

Both `pipe_from` methods borrow the source. Writer reads bytes with
`next_chunk`. SSE reads one item at a time with `next_item` and expects
prepared text by default. For records or event metadata, supply a
`via` callback.

    await $sse->pipe_from($cursor, via => sub ($row) {
        return $sse->send_json($row, event => 'progress', id => $row->{sequence});
    });

On either pipe the callback does the write. Return its Future or use
an async sub and await each operation. The pipe waits before reading
again. EOF leaves room for HTTP trailers or a final SSE event.

Give a reader that can wait forever a deadline or an explicit wakeup,
such as an `on_end` callback on its private subscription. The owner
releases the source after outstanding work settles. For WebSocket feeds
choose the frame type explicitly. Endpoint handlers finish before
`on_disconnect` releases an admitted session's subscription.

## Testing disconnects since 0.002002

Use a Core 0.7 and WWW 0.8 server with this version of Tools. Upgrade
both together. There is no runtime negotiation. An older server may
discard writes silently. An older app can now see a failed Future
where it expected success or a terminal event.

The test client provides the WWW 0.8 connection on HTTP, streaming HTTP,
SSE and WebSocket requests. `on_disconnect`, `on_complete` and `on_end`
each return a registration. Ignore the result or call `$registration->remove`
to withdraw just that callback. When using a transport with watermark
callbacks, call `on_high_water` and `on_drain` separately. Each returns
its own registration, so chaining the calls no longer works.

An interrupted test response retains the status and bytes already seen.
Check `disconnect_reason` even if the status was 200. An interrupted 2xx
has a false `is_success`. Before response start the status is `undef`.

## Reading and writing after peer loss

Await sends and HTTP or SSE reads. A lost connection fails the Future
with category `pagi.disconnected` and the connection reason as its first
detail. Remove handlers that expect a separate `ClientDisconnect`
exception from the request body. A clean early response can still end
the input with `http.disconnect` or `sse.disconnect`. Require the final
request chunk before committing an upload. WebSocket reads still report
the close code and text.

A handler that recovers from a failure makes its Future succeed. If
your middleware observes the error, pass it along so the transaction
owner can decide whether to roll back. With Perl 5.40 signatures and
Future::AsyncAwait that looks like this.

    await $app->($scope, $receive, $send)->catch(
        'pagi.disconnected' => async sub ($message, $category, $reason, @details) {
            warn "Import interrupted: $reason\n";
            return await Future->fail($message, $category, $reason, @details);
        },
    );

Commit accepted work before sending success. A failed reply can follow
a successful commit or a partial write. Retrying either blindly can
duplicate work.

In SSE and WebSocket subclasses, wrap `$args->{send}` or
`$args->{receive}` before calling `SUPER::prepare($args)`. The parent
stores the private callbacks in that call.

## Lifespan

Keep the class call `PAGI::Lifespan->wrap($app, startup => ..., shutdown => ...)`.
If you used `new`, `register`, `on_startup` or `on_shutdown`, gather those
calls into one startup callback and one shutdown callback at the entry point.
Start dependencies before their consumers and release them in reverse order.
Frameworks using `for_scope` or `handle` can wrap the application once or
retain their own lifespan event loop. Read per-worker resources from the
server's scope state in each request. [Lifespan API](lib/PAGI/Lifespan.pm)

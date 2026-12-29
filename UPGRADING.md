# Porting handlers from 0.002002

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

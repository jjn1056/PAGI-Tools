# Porting WebSocket and SSE cleanup from 0.002002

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

## Streaming responses since 0.002002

Use an async sub or return a Future directly for a stream body callback,
`produce`, optional `close`, `next_chunk` and `next_item`. An array reference
still works as `items`. An async sub does not make blocking I/O nonblocking.

Move resource setup into a request-local producer's `produce($writer)`
when possible. A conditional response can bypass the producer entirely.
Join every write before returning, including when one fails. Release
the resources you acquired in `close($outcome)`. This can run before
production if the peer already left. Guard custom loops with
`$writer->is_connected` and give required work a timeout.

Both `pipe_from` methods borrow the source. Use `next_chunk` for HTTP
bytes and `next_item` for complete SSE data. Only pending reads are
disposable. An audit in an issued send can fail after disconnect. At
EOF set any HTTP trailers or send a final SSE event while still live.
For SSE IDs and event names, use an explicit loop. For WebSocket feeds
choose the frame type explicitly. Endpoint handlers finish before
`on_disconnect` releases an admitted session's subscription.

## Testing disconnects since 0.002002

The test client provides the WWW 0.7 connection on HTTP, streaming HTTP,
SSE and WebSocket requests. `on_disconnect`, `on_complete` and `on_end`
each return a registration. Ignore the result or call `$registration->remove`
to withdraw just that callback. When using a transport with watermark
callbacks, call `on_high_water` and `on_drain` separately. Each returns
its own registration, so chaining the calls no longer works.

Writer, SSE and NDJSON await in-flight source reads. A reader that can
wait indefinitely needs a wakeup or a deadline. Check `is_connected` before sending again. The client warns once
per scope on the third discarded send. Await the complete send even if
the peer leaves while middleware is working.

## Lifespan

Keep the class call `PAGI::Lifespan->wrap($app, startup => ..., shutdown => ...)`.
If you used `new`, `register`, `on_startup` or `on_shutdown`, gather those
calls into one startup callback and one shutdown callback at the entry point.
Start dependencies before their consumers and release them in reverse order.
Frameworks using `for_scope` or `handle` can wrap the application once or
retain their own lifespan event loop. Read per-worker resources from the
server's scope state in each request. [Lifespan API](lib/PAGI/Lifespan.pm)

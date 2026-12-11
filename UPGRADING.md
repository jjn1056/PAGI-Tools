# Porting WebSocket and SSE cleanup from 0.002002

| Previously | Where the operation belongs |
|---|---|
| WebSocket or SSE `on_close` / `on(close => ...)` used to log connection end | Register `$socket->connection->on_end(sub { ... })`. The callback receives the PAGI reason and detail. On WebSockets, read the peer’s close code and reason from the connection. |
| `PAGI::App::WebSocket::Echo` provided a server for testing clients | Run [the echo example](examples/websocket/echo.pl). It echoes text and bytes, and the text command `bye` closes the connection. For custom `on_connect` or `on_disconnect` callbacks, subclass [PAGI::App::Endpoint::WebSocket](lib/PAGI/App/Endpoint/WebSocket.pm) and implement the async hooks. |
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

# Echo Room

From the rebuild root, run:

```sh
pagi-server -Ilib -Iexamples/websocket/echo-room/lib --workers 1 --host 127.0.0.1 --port 5000 \
  --app examples/websocket/echo-room/lib/EchoRoom/App.pm
```

Open <http://127.0.0.1:5000/>. Type a message and press Enter. The server reverses the text by grapheme, so an emoji or a letter with a combining accent stays together. The browser adds each server reply to the list.

For a code walkthrough, start with `call` in [EchoRoom::App](lib/EchoRoom/App.pm). Follow `http` to see where the app sets the session cookie, or `websocket` and then `echo_socket` to follow one connection from handshake through cleanup. [EchoRoom.pm](lib/EchoRoom.pm) tracks the sockets and echo history that belong to the same browser session.

The page and both session routes share a read-only `PAGI::Headers` object
for `Cache-Control: no-store`. Each response gets its own copy. Opening a
new room sets a cookie on the page response. Checking `/session` sends
the same cache policy without setting the cookie again.

## Try the connection lifecycle

1. Click **Test reconnect**. The browser closes its socket, reconnects automatically, and shows the same room number and history with a new socket number.
2. Open the same address in another tab. It joins the room as an additional connection. Each tab sees its own live replies. Opening or reconnecting a tab restores the latest 30 echoes from across the room.
3. Close both tabs, then reopen the address in the same browser. The room resumes through its HTTP-only cookie. A private browser window gets a separate room.
4. Click **Clear session**. The HTTP handler revokes the token, closes the room’s active sockets, and expires the cookie. Click **Start a new session** for an empty room.

Watch the server terminal. For example, closing one of two sockets might produce:

```text
room=1 socket=1 disconnected code=1000 cause=closed remaining=1 reason="Page leaving"
```

The browser tries to send a close frame on page departure. A reload can send the same reason as a tab close. The log includes the peer’s reason when supplied. If a device loses its network, that frame may never arrive. The server then detects a transport failure or a keepalive timeout. The example requests a ping every 15 seconds with a 10-second pong timeout. The connection’s end notification supplies the logged code and cause. The handler removes its visit when it exits, including when a message fails while the peer is still connected. Room numbers can be logged safely without exposing the cookie.

## Expiring idle rooms

In [EchoRoom::App](lib/EchoRoom/App.pm), `to_app` wraps the usual
`PAGI::App::Runnable` application with `PAGI::Lifespan`. Each worker runs
one `expire_rooms` loop. Once a minute it removes rooms that have
been idle for more than an hour and have no open sockets. The last socket
leaving restarts the idle period.

Between sweeps, `room_for` checks only the room named by the visitor's
cookie. An expired session gets HTTP 410 from `/session`, a reconnect is
refused, and opening the page creates a fresh room.

At shutdown the deferred callback signals the loop to stop and returns
its Future. The worker can finish without waiting out the minute. If the
loop fails, the app logs the error immediately and reports it at shutdown.

## Why reconnects use one worker

The cookie holds a token. The worker that served the page keeps the room
and its history in memory. If the WebSocket handshake reaches another
worker, that worker cannot find the token and refuses the connection
with HTTP 403. A restart clears the rooms.

To let any worker handle a reconnect, put the session and history in a
shared store keyed by the token. Keep open sockets in the worker that
accepted them. When a user clears a session, notify each worker so it
can close that session's sockets.

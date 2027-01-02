# PAGI::Tools examples

Use a server implementing Core 0.7 and WWW 0.8. Tools assumes those
protocol versions. When an HTTP or SSE upload is interrupted, the pending read
or the next read fails. A write interrupted in flight and a write attempted after loss both
fail with `pagi.disconnected`. Await each send and let its failure reach the
server unless the application has a reason to recover.

Run one app at a time from the Tools root with Perl 5.40 or later. The commands
below use the sibling PAGI and PAGI-Server checkouts. In each terminal set up
the client commands with `base=http://127.0.0.1:5000`. In the server terminal
define this function once.

```sh
run_example() {
    PERL_FUTURE_NO_XS=1 perl -Ilib -I../PAGI/lib -I../PAGI-Server/lib \
        -Iexamples/websocket/echo-room/lib ../PAGI-Server/bin/pagi-server \
        --host 127.0.0.1 --port 5000 --workers 1 --app "examples/$1"
}
```

Stop the server with Ctrl-C before changing apps. Each table links to the
file to run.

## Authentication

Run `run_example middleware/authentication.pl` for a [Bearer backend with
a custom user](middleware/authentication.pl). This port of a Starlette
example passes a backend object directly to the middleware. Its
`authenticate` method looks up the token. The three handlers are ordinary
functions. The local `requires` helper checks the scopes that the backend
explicitly grants.

```sh
curl -i "$base/"
curl -i "$base/profile"
curl -i -H 'Authorization: Bearer wrong' "$base/"
curl -i -H 'Authorization: Bearer alice-secret-token' "$base/profile"
curl -i -H 'Authorization: Bearer alice-secret-token' "$base/admin"
curl -i -H 'Authorization: Bearer bob-admin-token' "$base/admin"
```

Expect 200, 403, 401, 200, 403 and 200 in order. A guest can visit the
home page. A bad token gets a JSON 401 even there. Alice can view her
profile. Only Bob can see the admin metrics. The tokens are public demo
values. The example uses the Tools Bearer parser, so repeated Authorization
fields and malformed tokens get a 401 for invalid header format.

Run `run_example auth-notes/app.pl` to try [public and protected notes](auth-notes/README.md).
This app wraps an asynchronous callback with `PAGI::Auth::Backend->from_code`.
Alice has two tokens. Both can read the same notes, but only the editor
can publish. The example also shows a guest view and a service account.

Run `run_example auth-jwt-sandbox/app.pl` with `Crypt::JWT` 0.038 or newer
for the [JWT sandbox](auth-jwt-sandbox/README.md). Log in once in the
browser and use the same token to open the vault and browse the catalog.
One middleware check protects both routes. Compare the role in the signed
token with the scopes the app grants.

## Sessions

Run `run_example middleware/session.pl`. The [counter](middleware/session.pl)
uses one worker's memory. In another terminal, save the cookie and reuse
it to update a visitor's name. The second visit shows Ada. Resetting
starts the count over. Restarting the worker also clears all visits.

```sh
jar=$(mktemp)
curl -i -b "$jar" -c "$jar" "$base/visits"
curl -i -b "$jar" -c "$jar" -d Ada "$base/name"
curl -i -b "$jar" -c "$jar" "$base/visits"
curl -i -b "$jar" -c "$jar" -X POST "$base/reset"
```

Restart with `PAGI_SESSION_HEADER=X-Session-ID run_example middleware/session.pl`.
Copy the first response’s X-Session-ID value into `id` for the next request.

```sh
curl -i "$base/visits"
id='paste-the-value-here'
curl -i -H "X-Session-ID: $id" "$base/visits"
curl -i -H "X-Session-ID: $id" -X POST "$base/reset"
```

Keep the last received value until you see a replacement. An empty field
after `POST /reset` means discard it. Use these demo values only on loopback.

### Cookie login

Run `run_example auth-cookie-login/app.pl` and open
[the profile](http://127.0.0.1:5000/) in a browser. Sign in as `alice`
with password `demo`. Open the admin report to see a 403. Go back to
the profile, sign out and try `bob` with the same password. Bob can read
the report. After signing out, opening either page takes you to sign-in.

In the [login app](auth-cookie-login/app.pl), Session runs before
Authentication. The login handler verifies the demo credentials, rotates
the session ID and saves the username. Its 303 redirect triggers a new
request. The backend reads the username from the session and looks up the
account's current grants. The report checks `$auth->has_scope('admin')`.
Signing out destroys the session.

Use this example on loopback with one worker. It has public demo accounts
and keeps sessions in memory. The two forms check a session-bound token
in the app itself.

## Choosing a response format

Start with the [HTML and JSON endpoint](request/content-negotiation.pl)
to see how `preferred_type` selects a response and where to handle a 406.
For an interactive version, run [The Daily Special](request/daily-special/README.md).
Open <http://127.0.0.1:5000/> and change `Accept` to compare two replies.

```sh
run_example request/daily-special/app.pl
```

The [translated lunch greeting](request/language.pl) chooses the language.
GZip chooses whether to compress it. Look for both request headers in
`Vary`. Asking for `fr` gets `fr-CA`. Asking for `en-GB` with a lower
preference for French gets `en`. The last request gets a 406 because
the endpoint doesn't serve German.

```sh
run_example request/language.pl
# In the client terminal
curl -i "$base/"
curl -i --compressed -H 'Accept-Language: fr, en;q=0.5' "$base/"
curl -i -H 'Accept-Language: en-GB, fr;q=0.8' "$base/"
curl -i -H 'Accept-Language: de' "$base/"
```

## Save the transfer or skip the lookup

Run `run_example middleware/conditional-get.pl`. Try these three requests,
then switch to `run_example request/conditional-get.pl` and repeat them.

```sh
curl -i "$base/"                               # 200, 24 bytes
curl -i -H 'If-None-Match: "menu-7"' "$base/"  # 304, no body
curl -i -H 'If-None-Match: "menu-6"' "$base/"  # 200, 24 bytes
```

The replies are the same. The [middleware](middleware/conditional-get.pl)
compares the ETag after the app has prepared its response. The
[endpoint](request/conditional-get.pl) knows the published revision
before loading the menu. Watch stderr for `Loading menu 7` on the first
and third requests only. The example uses a small table in place of a
database query.

## Mount an existing PSGI application

Run the [PSGI bridge](app/psgi-bridge.pl) to serve two HTTP applications
in one worker. TrustedHosts checks both. URLMap mounts the native health
check at `/health` and the PSGI application at `/legacy`. Both mounts
match path prefixes. WrapPSGI accepts HTTP only.

```sh
run_example app/psgi-bridge.pl
# In the client terminal
curl -i "$base/health"
curl "$base/legacy/orders"
printf 'a\000\377' | curl -sS --data-binary @- "$base/legacy" | od -An -tx1
curl -i -H 'Host: other.test' "$base/legacy"
```

The orders request prints `/legacy` and `/orders` on separate lines.
The POST echoes the three bytes `61 00 ff`. The last request gets a 400
before the legacy application runs.

Replace `$legacy` with your PSGI coderef. Blocking work in the application
holds up this worker. See the [migration notes](../UPGRADING.md#mounting-a-psgi-application)
for callback and request header rules.

## Keep the public URL behind a proxy

Run `run_example middleware/behind-proxy.pl` on loopback. In this
[example](middleware/behind-proxy.pl), curl plays the part of a trusted
proxy. Use a test machine where you trust the other local processes.

```sh
curl -i -H 'Host: chat.example.com' "$base/health"          # 200
curl -i -H 'Host: chat.example.com' "$base/health/details"  # 307
curl -i -H 'Host: other.example' "$base/health"             # 400
curl -i -H 'Host: chat.example.com' "$base/rooms/7"         # 307
curl -i -H 'Host: shop.example.com:8443' \
    -H 'X-Forwarded-Proto: https' -H 'X-Forwarded-For: 203.0.113.9' \
    "$base/rooms/7"
```

The last request prints `https://shop.example.com:8443/rooms/7`. The
proxy passed the public port in Host and the allowlist includes that
exact authority. Forwarding the public scheme prevents a redirect loop.

ReverseProxy and TrustedHosts wrap every route. The app checks for the
exact HTTP path `/health` before calling HTTPSRedirect. A URLMap mount
at `/health` would also catch paths below it.

In deployment, restrict access to the listener and list only trusted
proxy addresses or networks. The last trusted proxy must set or remove
`X-Forwarded-For` and `X-Forwarded-Proto`. If you trust a Unix socket path,
restrict who can connect to it. Every process with access can supply
these fields.

Put AccessLog just inside ReverseProxy to log the effective address and
any HTTP refusals from TrustedHosts or HTTPSRedirect. Put Maintenance
inside ReverseProxy for client IP bypass rules. Use SecurityHeaders on
the secure routes for HSTS on HTTP and SSE.

## Share a value with logging middleware

Run `run_example middleware/stash.pl` and watch the server terminal.
The [order handler](middleware/stash.pl) stores the ID only when it finds
an order. The logger can read it after the handler returns, even though
URLMap gave the handler a copy of the scope.

```sh
curl -i "$base/orders/42"    # 200, logs order=42
curl -i "$base/orders/99"    # 404, logs order=-
```

## Switch maintenance mode on and off

Run `run_example middleware/maintenance.pl`. The [shop](middleware/maintenance.pl)
checks for a flag file on each HTTP request. In a second terminal, run these
commands from the Tools root. If the server has `PAGI_HOME` set, put the
flag there instead.

```sh
curl -i "$base/"                          # 200
touch examples/middleware/maintenance.flag
curl -i "$base/"                          # 503, Retry-After: 60
curl -i "$base/health"                    # 200, health check JSON
rm examples/middleware/maintenance.flag
curl -i "$base/"                          # 200 again
```

## Why run one worker?

The [SSE presence endpoint](endpoint/sse.pl) keeps its open streams in a
Perl hash. With `--workers 1`, opening a second tab brings the count to
two. If the tabs reach different workers, each tab sees one. This can
happen with two workers on one machine or one worker on each of two
nodes. Restarting a worker clears its hash.

The [WebSocket room](endpoint/websocket.pl) counts connections the same
way. In the [HTTP feed](response/stream.pl), `/publish` can report zero
followers while another worker has a client waiting on `/feed`.

Keep live sockets, streams and callbacks in the worker that owns them.
What needs to cross worker boundaries depends on the application.

- **Broadcast a message.** Publish it to a topic that every interested
  worker subscribes to. Each worker sends it to its own clients.
- **Count connections across workers.** Have each worker report its count
  under a unique worker ID. Sum the current counts and expire entries
  from workers that stop reporting.
- **Resume after a reconnect.** Store the session or event history under
  a stable ID that any worker can look up. See [Echo Room](websocket/echo-room/README.md).

| When you have | Start with | Who releases the resource |
|---|---|---|
| Raw send and receive channels | [PAGI examples](../../PAGI/examples/README.md) | The application |
| Encoded bytes | [HTTP feed](response/stream.pl) | The producer in `close` |
| A child writing to stdout | [Process report](response/process-report.pl) | The producer stops and reaps the child |
| Records or saved JSON lines | [NDJSON](response/ndjson-source.pl) | The cursor or byte producer |
| Complete SSE items | [Report feed](sse/feed.pl) | The handler or [endpoint](endpoint/sse.pl) |
| A two-way session | [WebSocket feed](websocket/feed.pl) | The session handler |

A producer, its optional `close`, and each `next_chunk` or `next_item` return a
Future. Use `async sub` or return a Future directly. If a read can wait
forever, arrange for the owner to wake it when the client leaves. Await
each send and cleanup outside that wait.

## Worker startup and cleanup

Run the [two-resource example](lifespan/resources.pl) in one terminal.

```sh
run_example lifespan/resources.pl
```

The worker creates a temporary directory and opens a visit log inside it.
Run `curl "$base/"` in another terminal, then inspect the log at the path
printed by the server. Each request adds a timestamp. Press Ctrl-C in the
server terminal. The worker closes and deletes the log before removing the
directory.

The example writes one line synchronously per request. For a busy
service, keep slow log writes off the event loop.

Now make the log open fail.

```sh
PAGI_FAIL_OPEN=1 run_example lifespan/resources.pl
```

The worker tries to open the log in a missing subdirectory. Watch for
`Created` and `Removed` with the same path. Startup fails, and the worker
never receives a shutdown event. Registering cleanup with `$defer` as soon
as the directory exists covers both paths.

[Echo Room](websocket/echo-room/README.md) uses the same pattern to stop
a background task. It runs once per worker. Each WebSocket handler still
releases its own visit when the connection ends.

## Try it in a browser

Run `run_example report-room/app.pl` and open [Report room](http://127.0.0.1:5000/).
This [SQLite example](report-room/README.md) uses `Future::IO::Function`,
DBI and DBD::SQLite. Close one or both SSE streams while the batch is
running. Rejoin to see whether it committed or rolled back. One viewer
has a two-second deadline so you can compare withdrawal with an empty
search result.

## 1. Raw PAGI

The [raw example index](../../PAGI/examples/README.md) has separate launch
instructions for HTTP streaming and upload, WebSocket echo and ticks, and SSE
broadcasts and endings. These six apps use only the PAGI channels.

## 2. HTTP bytes

Run `run_example response/stream.pl`. In [stream.pl](response/stream.pl)
`Feed::Producer` subscribes inside `produce` and releases the subscription
in `close`. Compare `/feed`, which calls `pipe_from`, with `/manual`, which
writes out the same loop. In `/download` the `via` callback counts the bytes,
updates the digest and returns the Future from `$writer->write($bytes)`.
The pipe waits for that write before reading the next chunk.

Open two terminals and run one command in each.

```sh
curl -N "$base/feed"
curl -N "$base/manual"
```

Both get the same greeting. In a third terminal run
`curl "$base/publish?message=hello"`. Both print `hello`. Stop one with Ctrl-C and
publish again. The response reports one follower and only that terminal
receives the line. The server logs `feed ended: disconnected` once per departure.

| Try in another terminal | What to look for |
|---|---|
| `curl -N "$base/feed-10s"` | `abort_after` ends the connection after ten seconds, even if messages keep arriving. The subscription still gets cleaned up. |
| `curl -N "$base/count"` | Three UTF-8 lines, one per second |
| `curl --raw -i "$base/download"` | The source file, then `content-digest` and `x-body-length` trailers |
| `curl -N "$base/events"` | One JSON object per city |
| `curl "$base/batch"` | `one`, `two` and `three` in order. The producer joins all three writes. A later audit failure takes precedence over an earlier disconnect. |
| `curl "$base/combined"` | `first` and `second`. The producer logs `finished` for both parts. Each successful open has one matching close. |

Run `run_example response/stream-source.pl` to repeat `/feed`, `/publish` and
`/feed-10s` with a [subscription that yields text](response/stream-source.pl).
Here the producer owns the subscription before the first write and calls
`write_text` for each message. It unsubscribes even if the greeting fails.

## 3. A child process as a byte source

Run `run_example response/process-report.pl` on a system with `fork` and
`Future::IO::Impl::IOAsync`. The [report producer](response/process-report.pl)
starts one fixed command in `produce`, pipes its own nonblocking stdout reads
and waits for the child in `close`.

| Try | Output and cleanup |
|---|---|
| `curl -s "$base/reports/bulk" \| tail -1` | `row 2000` and a server log ending in `reaped: finished, status 0` |
| `curl -N "$base/reports/ticker"` | Stop after `tick 1`. The log includes the PID, `reaped: disconnected` and the wait status. |
| `curl -i "$base/reports/missing"` | HTTP 404. No child starts. |

## 4. NDJSON values and bytes

Run `run_example response/ndjson.pl` and then `run_example response/ndjson-source.pl`.
The [callback](response/ndjson.pl) pushes items with `write_item`. The
[cursor](response/ndjson-source.pl) supplies one item per `next_item`.
In both cases the response encodes each value once.

| Try | Expected result |
|---|---|
| `curl -N "$base/people"` in either app | Three records beginning with Zoë. The server logs `people ended: finished`. |
| `curl -N "$base/sorted"` in either app | The same people with `city` first in each record |
| `curl -N "$base/broken"` in either app | One valid line, then an intentional encoder failure and a `failed` cleanup |
| `curl "$base/array"` in `ndjson.pl` | The response encodes two hashes as `{"id":1}` and `{"id":2}` on separate lines. |
| `curl "$base/bytes"` in `ndjson-source.pl` | The identical two lines, already encoded. `pipe_from` preserves the bytes. The producer logs `bytes ended: finished`. |

## 5. SSE payload and metadata

Run `run_example sse/feed.pl`. The [three handlers](sse/feed.pl) each use a
fresh subscription. They send a final `done` event after EOF and close while
live. `with_cleanup` waits for the handler to unsubscribe even if the last
send fails. Look for one `report unsubscribed` in the log per request.

```sh
curl -N -H 'Accept: text/event-stream' "$base/piped"
curl -N -H 'Accept: text/event-stream' "$base/manual"
curl -N -H 'Accept: text/event-stream' "$base/json"
```

On `/piped`, the `via` callback sends each report as JSON and each status
as text. The callback returns the send Future so `pipe_from` can wait
before reading again. The report keys stay in the payload. JSON key order
can vary.

```text
data: {"event":"progress","sequence":4200,"percent":50,"id":7}

```

On `/manual` the handler writes out the loop and passes the event name
and sequence number to `send_json`. A `via` callback can do the same.
The report ID stays 7 across updates. A browser can send sequence 4200 back
as `Last-Event-ID`. This example always starts at the beginning. See
[job-progress.pl](sse/job-progress.pl) for a handler that resumes.

```text
event: progress
data: {"sequence":4200,"event":"progress","percent":50,"id":7}
id: 4200

```

Both routes then send `ready`, `0`, an empty event and two `data` lines
for one multiline message. On `/json`, the callback calls `send_json` for every item,
so the corresponding data is `"ready"`, `0`, `""` and `"a\nb"`.

For the following apps, use `curl -N -H 'Accept: text/event-stream'`
with the arguments in the second column.

| Start with `run_example` | Client arguments | What to look for |
|---|---|---|
| [endpoint/sse.pl](endpoint/sse.pl) | `"$base/presence"` | Open a second tab to see the count rise to 2. Close it to return to 1. |
| [endpoint/sse.pl](endpoint/sse.pl) | `"$base/feed"` | `bulletin 1`, then another every two seconds. Each departure logs `bulletin unsubscribed` from `on_disconnect`. |
| [sse/job-progress.pl](sse/job-progress.pl) | `-H 'Last-Event-ID: 2' "$base/jobs"` | Resume at `complete`, ID 3. Resuming after 3 returns HTTP 204. |
| [sse/post-topic.pl](sse/post-topic.pl) | `-d builds "$base/topics"` | A `subscribed` event with `builds`, then close |

The [topic handler](sse/post-topic.pl) waits for the final request event,
even when the first chunk already says `builds`. The [progress handler](sse/job-progress.pl)
can afford to attempt the next small update after a delay. The feed checks
that the stream is still open before pulling another item. The
[bulletin endpoint](endpoint/sse.pl) passes `end_future` to its timer so an idle
subscription wakes on disconnect. Its `on_disconnect` hook awaits release.

## 6. WebSocket messages

Run `run_example websocket/feed.pl`.
In a second terminal run
`websocat ws://127.0.0.1:5000/feed`. The [feed](websocket/feed.pl) sends
JSON text frames such as `{"tick":1}`. Type `bye` between ticks. The handler
keeps one command reader across all ticks. A tick can go out while middleware
is still processing your `bye`. Once delivered, the command stops the idle
feed pull before one Close with code 1000. An outstanding send settles first,
even if the command reader fails during that send. If the connection drops,
the handler still awaits an outstanding command and reports any independent
failure. Both exits release the subscription and log `ticks unsubscribed`.

| Start with `run_example` | Try | Expected result |
|---|---|---|
| [websocket/echo.pl](websocket/echo.pl) | `websocat ws://127.0.0.1:5000/` | Text and binary echo. Type `bye` to close. |
| [endpoint/websocket.pl](endpoint/websocket.pl) | `websocat ws://127.0.0.1:5000/room` | Send `hello` in two sessions. The JSON reply includes the member count. |
| [websocket/echo-room/lib/EchoRoom/App.pm](websocket/echo-room/README.md) | Open `http://127.0.0.1:5000/` and type `hello` | The browser shows `olleh`. The room tracks each visit and releases its socket on exit. |

Run `PERL_FUTURE_NO_XS=1 prove -lv -I../PAGI-Server/lib t/example-*.t` to exercise the routes and
controlled failure cases.

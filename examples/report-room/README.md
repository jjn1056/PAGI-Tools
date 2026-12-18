# Report room

One POST starts a SQLite batch. Two server-sent event streams watch it.
Try closing a tab between the first insert and the second.

## Run it

Use a system with `fork`, Perl 5.24 or later and the sibling PAGI-Server
checkout supporting Core 0.7 and WWW 0.8. Run from the repository root.

```sh
cpanm --installdeps .
cpanm --installdeps examples/report-room
perl -Ilib -I../PAGI/lib -I../PAGI-Server/lib ../PAGI-Server/bin/pagi-server \
  --host 127.0.0.1 --port 5022 --workers 1 --app examples/report-room/app.pl
```

Open [the room](http://127.0.0.1:5022/). Choose **All sales** and click
**Run batch**. The waiting count comes from the server. Viewer A gives up
after two seconds. Viewer B gets the two receipts after six seconds.
Click **Rejoin** on A to get the same result.

| Try this | What to look for |
| --- | --- |
| Run **Sales of $20 or more** | Both sales commit. B receives an empty report. A stopped waiting. |
| Disconnect B and let A time out | The count falls to zero. The job completes. Either viewer can rejoin. |
| Run **Duplicate ticket** and close the page | Check the server log, then reopen the page. The transaction rolled back and the child counted zero remaining rows. |
| Open a second tab during a run | Each tab adds its own two viewers. Closing one tab leaves the other alone. |

## Follow the work

In [app.pl](app.pl), each `PAGI::SSE` handler gets a separate
[Future::Interest](../../lib/Future/Interest.pm) object.

```perl
my $display = Future::Interest->new(until => $sse->connection->end_future);
my $view = $display->observe($job->{work});
```

Viewer A's private timer calls `$display->withdraw`. Disconnecting
either viewer ends its own interest. In both cases the worker retains the
original Future. Check `$display->was_withdrawn($view)` on the original
view to distinguish a deadline from an empty result. Await sends
separately so middleware can still finish or report a failure.

For the smallest HTTP version, see [shared-report.pl](../response/shared-report.pl).

[Batch.pm](Batch.pm) starts [ledger.pl](ledger.pl) in a child process.
SQLite and the six-second pause run there. The parent reads the small JSON
result asynchronously, reaps the child and logs failures even when the
last viewer has left. Graceful shutdown waits for that work within the
server's shutdown deadline.

One worker keeps the latest batch in memory. A second POST while busy
returns 409 with the current batch. The page polls `GET /state` to show
progress independently of the SSE connections. If the POST reply is lost,
check `GET /state` before starting another batch. The accepted job keeps
running even if the response write fails. Each child uses a fresh
in-memory database. Restarting the worker loses the result. For durable
jobs or several workers, use a shared job store.

To watch from a terminal, use the `id` from the POST in place of `1`.
Press Ctrl-C during the wait, then query the state.

```sh
curl -X POST http://127.0.0.1:5022/run/sales
curl -N -H 'Accept: text/event-stream' http://127.0.0.1:5022/watch/1
curl http://127.0.0.1:5022/state
```

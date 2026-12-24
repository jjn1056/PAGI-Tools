# Report room

One POST starts a SQLite batch. Two server-sent event streams watch it.
Try closing a tab between the first insert and the second.

## Run it

Use a system with `fork`, Perl 5.26 or later and the sibling PAGI-Server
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

In [app.pl](app.pl), each handler borrows the same batch Future. Only
its end observer and optional timer belong to that viewer.

```perl
my $wait = select_ready($work,
    owned   => [$sse->connection->end_future],
    timeout => $short && !$work->is_ready ? Future::IO->sleep(2) : undef,
);
++$job->{state}{waiting};
$wait->on_ready(sub { --$job->{state}{waiting} });

my @ready = await $wait;
return unless $sse->is_started;
```

[Future::Ready](https://metacpan.org/pod/Future::Ready) retires the
observer and timer when the wait ends. The counter also drops if someone
cancels the handler while it waits. An empty `@ready` means the deadline
expired. A completed batch appears in `@ready` even if it returned no
rows or failed. Read the result from `$work` and await each send separately.

For the smallest HTTP version, see [shared-report.pl](../response/shared-report.pl).

[Batch.pm](Batch.pm) uses `Future::IO::Function->call_once` to run the
whole SQLite transaction in a fresh child. During the six-second pause
between inserts, the server can still answer `GET /state` and accept
new viewers. `call_once` reaps the child before returning the rows or
reporting an error. The server logs the outcome even if every viewer
has left. Graceful shutdown waits for the batch within the server's
shutdown deadline.

One worker keeps the latest batch in memory. Run with `--workers 1` so
the POST, both viewers and `GET /state` all see that batch. Another
worker can be idle or have a different batch with the same number.
A second POST to a busy worker returns 409 with the current batch.
The page polls `GET /state` to show progress independently of the SSE
connections. If the POST reply is lost,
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

# Public notes with Bearer authentication

From the Tools root, define [run_example](../README.md) and run
`run_example auth-notes/app.pl` with Perl 5.40 or newer. The example keeps
notes in one worker's memory. Restart the worker to reset the list.

In another terminal, read the public list as a guest. Then ask who holds
the reader token and try publishing with it. The reader sees Alice's name
and her `notes:read` grant. The write gets a 403 with the required scopes
in `WWW-Authenticate`.

```sh
base=http://127.0.0.1:5000
curl -i "$base/notes"
curl -i -H 'Authorization: Bearer alice-reader' "$base/me"
curl -i -H 'Authorization: Bearer alice-reader' -H 'Content-Type: application/json' \
    -d '{"text":"A reader cannot publish"}' "$base/notes"
```

Use Alice's editor token to publish a note, then export the list with
the service token.

```sh
curl -i -H 'Authorization: Bearer alice-editor' -H 'Content-Type: application/json' \
    -d '{"text":"First note"}' "$base/notes"
curl -i -H 'Authorization: Bearer export-service' "$base/notes/export"
```

| Demo token | User | Grants |
| --- | --- | --- |
| `alice-reader` | Alice | `notes:read` |
| `alice-editor` | Alice | `notes:read` and `notes:write` |
| `export-service` | Note exporter | `notes:read` |
| `expired-token` | Guest | None |

[The backend](app.pl) supplies a guest for a missing, malformed or
rejected token. The public list always works for guests. Try
`curl -i -H 'Authorization: Bearer expired-token' "$base/me"` to see how
a protected endpoint answers. Expired and unknown tokens both get
`401` with `invalid_token`. An unavailable store fails the request.

These tokens are public fixtures. Replace the in-memory lookup with your
own verifier for real credentials. The application owns JWT validation,
token exchange and on-behalf-of flows.

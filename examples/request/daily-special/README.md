# The Daily Special

One lunch special, four representations. Change the `Accept` header and
compare two real responses from `GET /special`. The Perl endpoint chooses
what to send. The browser displays the response, including a 406.

From the Tools root with Perl 5.40 or later, run

```sh
pagi-server -Ilib --host 127.0.0.1 --port 5000 --app examples/request/daily-special/app.pl
```

With the sibling checkouts, use `run_example request/daily-special/app.pl`
from the [examples guide](../../README.md). Open <http://127.0.0.1:5000/>.

## Try it

Click **Prefer HTML**, then **Send**. The menu card wins even though
**Accepts JSON?** says yes. Change `text/html` to `text/html;q=0.1`
and send again. JSON wins. The previous response stays alongside it.
**Raw body** shows the bytes rendered as text, before preview or pretty
printing. **Reset** clears both results and restores `*/*`.

`$req->preferred_type(@offers)` chooses among the four formats.
`$req->accepts('application/json')` answers a narrower question about
one of them. The demo exposes that answer in `X-Accepts-JSON`. The endpoint
sets `Vary: Accept` on every response from `/special`.

| Preset | Accept | Result |
| --- | --- | --- |
| Any type | `*/*` | HTML is first in the server's offer order. |
| Prefer JSON | `*/*, application/json` | JSON has the more specific match at equal weight. |
| Prefer HTML | `text/html, application/json;q=0.5` | Both are acceptable. HTML has the higher weight. |
| Exclude HTML | `text/html;q=0, */*` | The exact exclusion wins over the wildcard. JSON is next. |
| Exclude UTF-8 HTML | `text/html; charset="UTF-8";q=0, text/*` | 406. The charset exclusion rules out the only text offer. |
| Menu v1 | `application/vnd.example.special+json; version=1` | The price is the string `"$8.50"`. |
| Menu v2 | `application/vnd.example.special+json; version=2` | The price has `cents` and `currency`. Check the version in `Content-Type`. |
| Menu v3 | `application/vnd.example.special+json; version=3` | 406. The response lists all four supported formats. |

## Send individual header fields

A browser can supply or combine fields. Use curl to see how the endpoint
treats an omitted header, an empty field and two separate fields.

```sh
url=http://127.0.0.1:5000/special
curl -i -H 'Accept:' "$url"                                   # missing, HTML
curl -i -H 'Accept;' "$url"                                   # empty, 406
curl -i -H 'Accept: text/html;q=0' -H 'Accept: */*' "$url"    # repeated, JSON
```

See [app.pl](app.pl) for the selection and rendering code, or start with
the [two-format endpoint](../content-negotiation.pl).

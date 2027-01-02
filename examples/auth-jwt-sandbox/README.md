# One login for two protected routes

Run this demo on loopback. Anyone who can reach `POST /login` gets a token
for `alice_dev`. The app never asks for a password.

From the Tools root, use Perl 5.40 or newer and define
[run_example](../README.md). The sandbox has one extra dependency,
[Crypt::JWT](https://metacpan.org/pod/Crypt::JWT) 0.038 or newer.

```sh
cpanm --installdeps examples/auth-jwt-sandbox
run_example auth-jwt-sandbox/app.pl
```

Open <http://127.0.0.1:5000/> and try the vault and catalog before
logging in. Both should challenge you. Log in once, then try both again.
The page sends the same `Authorization: Bearer <token>` header to each.

The vault shows Alice's `developer` role and her one grant,
`authenticated`. The catalog returns a list of items. Its handler never
checks who you are. In [app.pl](app.pl), `URLMap` mounts both routes
under `/protected` with two layers of middleware.

1. `PAGI::Middleware::Authentication` calls the token backend. The backend
   uses `Crypt::JWT` to verify the signature and expiration. It keeps the
   claims in `$auth->credentials` and assigns the scopes itself.
2. `JWTSandbox::RequireLogin` reads `PAGI::Auth->from($scope)` and either
   challenges the caller or passes the request to the endpoint.

The check runs before the endpoint chooses a child path. Try
`/protected/missing` as a guest and you get 401. With a valid token
you get 404. The public page and login sit outside the mount.

## Compare the challenges

The last three buttons send requests to the vault without changing the
token stored in the page. Both protected routes use the same policy.

| Authorization field | Status | Bearer challenge |
| --- | --- | --- |
| Missing or another scheme | 401 | `realm="jwt-sandbox"` only |
| Invalid or expired JWT | 401 | Adds `error="invalid_token"` |
| `Bearer first second` or repeated fields | 400 | Adds `error="invalid_request"` |
| Valid token issued by this app | 200 | None |

The token expires after one hour. Reloading the page forgets the token.
Each app instance generates a fresh signing key, so restarting the app
invalidates earlier tokens. Use one worker for this demo.

Run `PERL_FUTURE_NO_XS=1 prove -lv t/example-auth-jwt-sandbox.t` to
exercise both routes, including expired tokens and a signed claim that
says `admin` without granting that scope.

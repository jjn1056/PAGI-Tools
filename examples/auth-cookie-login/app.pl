#!/usr/bin/env perl
# Local demo only. Run with one worker and open / in a browser.
use v5.40;

package CookieLogin;
use parent 'PAGI::App::Endpoint::HTTP';
use Crypt::URandom ();
use Future::AsyncAwait;
use PAGI::Auth;
use PAGI::Auth::Backend;
use PAGI::Lifespan;
use PAGI::Middleware::Authentication;
use PAGI::Middleware::ErrorHandler;
use PAGI::Middleware::Session;
use PAGI::Middleware::Session::State::Cookie;
use PAGI::Middleware::Session::Store::Memory;
use PAGI::Response::HTML;
use PAGI::Response::Redirect;
use PAGI::Response::Text;
use PAGI::Session;
use PAGI::Utils qw(with_middleware);

# The username is the account ID in this demo. Look up current grants
# on each request so the session never needs a copy of the permissions.
my %accounts = (
    alice => { name => 'Alice', scopes => [] },
    bob   => { name => 'Bob',   scopes => ['admin'] },
);

sub session_user ($conn) {
    my $id = PAGI::Session->from($conn)->get('user_id', '');
    my $account = $accounts{$id} or return PAGI::Auth->anonymous;
    return PAGI::Auth->authenticated(user => $account->{name}, scopes => $account->{scopes});
}

sub redirect ($path) { PAGI::Response::Redirect->new(status => 303, url => $path) }
sub missing () { PAGI::Response::Text->new(status => 404, content => 'Not Found') }

sub page ($title, $body, $status = 200) {
    return PAGI::Response::HTML->new(status => $status, headers => ['cache-control' => 'no-store'],
        content => <<"HTML");
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$title | PAGI</title>
<link rel="icon" href="data:,">
<style>
body { margin: 12vh auto; padding: 0 1.5rem; max-width: 24rem;
       background: #f6f6ef; color: #19352f; font: 1rem/1.5 system-ui }
small { color: #306651; letter-spacing: .12em; font-weight: bold }
h1 { font: bold 2.5rem Georgia, serif; margin: .5rem 0 }
a { color: #11634e }
input, button { display: block; margin: .3rem 0 1rem; padding: .7rem;
                border: 1px solid #83958e; border-radius: .4rem; font: inherit }
input { box-sizing: border-box; width: 100% }
button { background: #135644; color: white; padding-inline: 1.5rem; cursor: pointer }
[role=alert] { color: #9a3019 }
</style>
<main>
<small>PAGI / SESSION DEMO</small>
<h1>$title</h1>
$body
</main>
</html>
HTML
}

# Both forms carry a random value tied to this browser's session.
sub new_token () { unpack 'H*', Crypt::URandom::urandom(32) }

sub login_form ($session, $failed = 0) {
    $session->set(csrf_token => new_token()) unless $session->exists('csrf_token');
    my $token = $session->get('csrf_token');
    my $error = $failed ? '<p role="alert">Invalid username or password.</p>' : '';
    return page('Sign in', <<"HTML");
<p>Sign in as <b>alice</b> (member) or <b>bob</b> (admin).
The password for both accounts is <b>demo</b>.</p>
$error
<form method="post" action="/login">
  <input type="hidden" name="csrf_token" value="$token">
  <label>Username <input name="username" autocomplete="username" required></label>
  <label>Password <input type="password" name="password" autocomplete="current-password" required></label>
  <button>Sign in</button>
</form>
HTML
}

sub get ($self, $req) {
    my $path = $req->path;
    return login_form(PAGI::Session->from($req)) if $path eq '/login';
    return PAGI::Response::Text->new(status => 405, headers => [allow => 'POST'],
        content => 'Method Not Allowed') if $path eq '/logout';
    return missing() unless $path eq '/' || $path eq '/admin';

    my $auth = PAGI::Auth->from($req);
    return redirect('/login') unless $auth->is_authenticated;
    if ($path eq '/admin') {
        my $back = '<p><a href="/">Back to profile</a></p>';
        return page('Access denied', "<p>This report requires the admin scope.</p>$back", 403)
            unless $auth->has_scope('admin');
        return page('Admin report', "<p>Active projects: 4</p>$back");
    }

    my $token = PAGI::Session->from($req)->get('csrf_token');
    return page('Hello, ' . $auth->user, <<"HTML");
<p>Only admins can open the <a href="/admin">admin report</a>.</p>
<form method="post" action="/logout">
  <input type="hidden" name="csrf_token" value="$token">
  <button>Sign out</button>
</form>
HTML
}

async sub post ($self, $req) {
    my $path = $req->path;
    return missing() unless $path eq '/login' || $path eq '/logout';
    my $session = PAGI::Session->from($req);
    my $form = await $req->form_params(strict => 1);
    my $token = $session->get('csrf_token', undef);
    return page('Form expired', '<p><a href="/login">Sign in again</a></p>', 403)
        unless defined $token && ($form->get('csrf_token') // '') eq $token;

    if ($path eq '/logout') {
        $session->destroy;
        return redirect('/login');
    }

    # Public demo accounts only. A real app verifies credentials here.
    my $id = $form->get('username') // '';
    return login_form($session, 1)
        unless exists $accounts{$id} && ($form->get('password') // '') eq 'demo';

    # Authentication has already run. The redirected GET sees the new user.
    $session->regenerate->set(user_id => $id, csrf_token => new_token());
    return redirect('/');
}

PAGI::Lifespan->wrap(with_middleware(
    CookieLogin->new,
    PAGI::Middleware::ErrorHandler->new,
    PAGI::Middleware::Session->new(
        state => PAGI::Middleware::Session::State::Cookie->new(cookie_name => 'demo_login'),
        store => PAGI::Middleware::Session::Store::Memory->new,
    ),
    PAGI::Middleware::Authentication->new(
        backend => PAGI::Auth::Backend->from_code(\&session_user),
    ),
));

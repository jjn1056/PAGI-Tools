use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::App::Endpoint::HTTP;
use PAGI::Request;
use PAGI::Response::Text;
use PAGI::Test::Client;
use PAGI::Utils ();

package Local::Request { use parent 'PAGI::Request' }
sub request {
    return Local::Request->new(scope => { type => 'http', method => $_[0], path => '/' },
        receive => sub { die 'unexpected body read' });
}

package Local::Read {
    use parent 'PAGI::App::Endpoint::HTTP';
    sub get { PAGI::Response::Text->new(content => 'fallback ' . $_[1]->method) }
}
package Local::Head { use parent 'PAGI::App::Endpoint::HTTP'; sub head { PAGI::Response->new(status => 202) } }
package Local::Extended {
    use parent -norequire, 'Local::Read';
    sub query { Future->done(PAGI::Response::Text->new(content => 'query')) }
}
package Local::Verbs {
    use parent -norequire, 'Local::Read';
    sub head    { PAGI::Response->new(status => 202) }
    sub options { PAGI::Response->new(status => 200) }
    sub post    { PAGI::Response::Text->new(content => 'post') }
    sub put     { PAGI::Response::Text->new(content => 'put') }
    sub patch   { PAGI::Response::Text->new(content => 'patch') }
    sub delete  { PAGI::Response::Text->new(content => 'delete') }
}
package Local::Returns {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Class::Tiny qw(handler);
    sub get { $_[0]->handler->($_[1]) }
}
package Local::Provider {
    sub new { bless { conversions => 0 }, shift }
    sub to_app { ++$_[0]{conversions}; die 'unexpected conversion during dispatch' }
}
package Local::Custom405 {
    use parent -norequire, 'Local::Read';
    use Class::Tiny qw(answer);
    sub method_not_allowed {
        my ($self, $req, @allowed) = @_;
        die 'wrong refusal arguments' unless $req->method eq 'PUT' && "@allowed" eq 'GET HEAD OPTIONS';
        return Future->done($self->answer);
    }
}

is [Local::Read->allowed_methods], [qw(GET HEAD OPTIONS)];
is [Local::Read->new->allowed_methods], [qw(GET HEAD OPTIONS)];
is [Local::Head->allowed_methods], [qw(HEAD OPTIONS)];
is [Local::Extended->allowed_methods], [qw(GET HEAD OPTIONS QUERY)];
my $read = Local::Read->new;
is $read->dispatch(request('HEAD'))->get->body, 'fallback HEAD';
my $verbs = Local::Verbs->new;
is $verbs->dispatch(request('HEAD'))->get->status, 202;
is $verbs->dispatch(request('OPTIONS'))->get->status, 200;
for my $verb (qw(POST PUT PATCH DELETE)) {
    is $verbs->dispatch(request($verb))->get->body, lc($verb);
}
is(Local::Extended->new->dispatch(request('QUERY'))->get->body, 'query');
my $opts = $read->dispatch(request('OPTIONS'))->get;
is [$opts->status, $opts->body, $opts->headers], [204, '', [['allow', 'GET, HEAD, OPTIONS']]];

my $req = request('GET');
my $provider = Local::Provider->new;
for my $value ($opts, $provider, sub { die 'unexpected invocation' }) {
    for my $result ($value, Future->done($value)) {
        my $ep = Local::Returns->new(handler => sub { is $_[0], exact_ref($req); return $result });
        is $ep->dispatch($req)->get, exact_ref($value), 'dispatch preserves the application';
    }
}
is $provider->{conversions}, 0;
for my $bad (sub { return }, sub { 'hello' }, sub { {} }) {
    like dies { Local::Returns->new(handler => $bad)->dispatch($req)->get }, qr/application/;
}
for my $fail (sub { die "broken handler\n" }, sub { Future->fail("broken handler\n") }) {
    like dies { Local::Returns->new(handler => $fail)->dispatch($req)->get }, qr/broken handler/;
}

for my $method (qw(PUT NEW CALL)) {
    my $answer = $read->dispatch(request($method))->get;
    my $res = PAGI::Test::Client->new(app => $answer)->get('/');
    is [$res->status, $res->content, $res->header_all('allow')],
        [405, 'Method Not Allowed', ['GET, HEAD, OPTIONS']];
}

my $start = { type => 'http.response.start', status => 405, headers => [
    ['Allow', 'PUT'], ['set-cookie', 'a=1'], ['ALLOW', 'GET'], ['set-cookie', 'b=2']
]};
my $answer = sub {
    my ($scope, $receive, $send) = @_;
    return $send->($start)->then(sub { $send->({type => 'http.response.body', body => ''}) });
};
my $ep = Local::Custom405->new(answer => $answer);
my $wrapped = $ep->dispatch(request('PUT'))->get;
my $reply = PAGI::Test::Client->new(app => $wrapped)->get('/');
is $reply->header_all('allow'), ['GET, HEAD, OPTIONS'];
is $reply->header_all('set-cookie'), ['a=1', 'b=2'];
is(PAGI::Test::Client->new(app => $answer)->get('/')->header_all('allow'), ['PUT', 'GET']);
done_testing;

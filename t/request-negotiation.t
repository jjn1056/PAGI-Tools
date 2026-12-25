use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Request;

my $scope = {
    type => 'http', method => 'POST', path => '/',
    headers => [
        ['content-type', 'application/json'],
        ['accept', 'application/json;q=0.3'],
        ['accept', 'text/html'],
        ['accept-language', 'fr-CA, en;q=0.2'],
        ['accept-encoding', 'br, gzip;q=0.5'],
    ],
};
my $reads = 0;
my $receive = sub { ++$reads; Future->done({type => 'http.request', body => '{}'}) };
my $req = PAGI::Request->new(scope => $scope, receive => $receive);

ok $req->is_json, 'the input is JSON';
ok $req->accepts('application/json'), 'JSON is an acceptable reply';
ok !$req->accepts('image/png');
is $req->preferred_type(qw(application/json text/html)), 'text/html', 'HTML is preferred';
is $req->preferred_type('application/json'), 'application/json', 'different offers, same request';
is $req->preferred_type(qw(json html)), undef, 'no implicit shortcuts';
ok !$req->accepts('text/*'), 'offer a concrete representation';
is $req->preferred_language(qw(en fr-CA)), 'fr-CA', 'select a translation';
is $req->preferred_language(qw(en fr)), 'fr', 'fall back to generic French';
is $req->preferred_language(qw(fr-FR en)), 'en', 'no implicit switch to another region';
is $req->preferred_language('de'), undef;
is $req->preferred_encoding(qw(gzip br identity)), 'br', 'select a content coding';
is $req->preferred_encoding(qw(identity gzip)), 'gzip', 'choose again from available codings';

{
    package Local::Refuse;
    use parent 'PAGI::Request';
    sub preferred_type { undef }
}
my $other = Local::Refuse->new(scope => $scope, receive => $receive);
ok !$other->accepts('application/json'), 'accepts honors the subclass selection policy';
is $reads, 0, 'selection never calls receive';
is $req->body->get, '{}', 'the body is still available';
is $reads, 1;
done_testing;

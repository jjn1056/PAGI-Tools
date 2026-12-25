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

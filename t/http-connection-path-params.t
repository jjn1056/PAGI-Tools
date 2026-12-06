use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

my $scope = { type => 'http', path => '/orders/42' };
my $conn = PAGI::HTTPConnection->new(scope => $scope);
is $conn->path_params, {}, 'no match yet';
ok !exists $scope->{path_params}, 'reading leaves the scope alone';
like dies { $conn->path_params(strict => 1) }, qr/path_params not set/, 'require a match explicitly';
is $conn->path_param('id', strict => 0), undef, 'optional capture before routing';
like dies { $conn->path_param('id') }, qr/path_param 'id' not found.*No path params set/,
    'required capture before routing';

$scope->{path_params} = {};
is $conn->path_params(strict => 1), exact_ref($scope->{path_params}), 'a route can capture zero names';
$scope->{path_params} = { id => '0', empty => '', optional => undef };
is $conn->path_param('id'), '0', 'zero is a capture';
is $conn->path_param('empty'), '', 'empty string is a capture';
is $conn->path_param('optional'), undef, 'present undef is a capture';
like dies { $conn->path_param('missing') }, qr/Available: empty, id, optional/, 'miss lists names in order';
my $bytes = "\x85\xA0\xC3\xA0\xC9";
$scope->{path_params} = { next => $bytes };
is $conn->path_param('next'), $bytes, 'new match replaces prior captures without decoding';
is $conn->path_param('id', strict => 0), undef, 'no stale capture';
like dies { $conn->path_params(other => 1) }, qr/Unknown options to path_params: other/, 'collection options';
like dies { $conn->path_param('next', other => 1) }, qr/Unknown options to path_param: other/, 'named options';

{
    package Local::Connection;
    use parent 'PAGI::HTTPConnection';
    sub path_params { return { id => 'framework capture' } }
    sub _default_path_param_strict_opt { return 0 }
}
my $custom = Local::Connection->new(scope => {});
is $custom->path_param('id'), 'framework capture', 'named reader uses subclass captures';
is $custom->path_param('missing'), undef, 'subclass can default to optional';
like dies { $custom->path_param('missing', strict => 1) }, qr/not found/, 'explicit strictness wins';

subtest 'order lookup example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/path-params.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->get('/orders/42')->json, { order_id => '42' }, 'handler reads router capture';
    is $client->get('/orders')->status, 404, 'unmatched path';
};
done_testing;

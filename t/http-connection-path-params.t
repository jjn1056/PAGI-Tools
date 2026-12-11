use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

my $scope = { type => 'http', path => '/orders/42' };
my $conn = PAGI::HTTPConnection->new(scope => $scope);
is $conn->path_params, {}, 'no match yet';
is $conn->path_param('id'), undef, 'no capture before routing';
ok !exists $scope->{path_params}, 'reading leaves the scope alone';

$scope->{path_params} = {};
is $conn->path_params, exact_ref($scope->{path_params}), 'a route can capture zero names';
$scope->{path_params} = { id => '0', empty => '', optional => undef };
is $conn->path_param('id'), '0', 'zero is a capture';
is $conn->path_param('empty'), '', 'empty string is a capture';
is $conn->path_param('optional'), undef, 'present undef is a capture';
is $conn->path_param('missing'), undef, 'uncaptured name';
my $bytes = "\x85\xA0\xC3\xA0\xC9";
$scope->{path_params} = { next => $bytes };
is $conn->path_param('next'), $bytes, 'new match replaces prior captures without decoding';
is $conn->path_param('id'), undef, 'no stale capture';

{
    package Local::Connection;
    use parent 'PAGI::HTTPConnection';
    sub path_params { return { id => 'framework capture' } }
}
my $custom = Local::Connection->new(scope => {});
is $custom->path_param('id'), 'framework capture', 'named reader uses subclass captures';
is $custom->path_param('missing'), undef, 'missing name in subclass captures';

subtest 'order lookup example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/path-params.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->get('/orders/42')->json, { order_id => '42' }, 'handler reads router capture';
    is $client->get('/orders')->status, 404, 'unmatched path';
};
done_testing;

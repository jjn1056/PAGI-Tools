use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Auth;
use PAGI::Auth::Backend;
use PAGI::HTTPConnection;

my $class = 'PAGI::Auth::Backend';
like dies { $class->from_code }, qr/code reference/;
for my $bad (undef, 'authenticate', {}, bless({}, 'Local::Other')) {
    like dies { $class->from_code($bad) }, qr/code reference/;
}
like dies { $class->from_code(sub {}, sub {}) }, qr/code reference/;

my $conn = PAGI::HTTPConnection->new(scope => {type => 'http'});
my $result = PAGI::Auth->authenticated(user => 0);
my $calls = 0;
my $backend = $class->from_code(sub {
    ++$calls;
    is [@_], [exact_ref($conn)], 'the callback only receives the connection';
    return $result;
});
is $calls, 0, 'wrapping never runs the callback';
is $backend->authenticate($conn), exact_ref($result);
is $calls, 1;

my $pending = Future->new;
my $async = $class->from_code(sub { $pending });
is $async->authenticate($conn), exact_ref($pending), 'the original Future passes through';
$pending->done($result);

my $error = bless {}, 'Local::Outage';
my $unavailable = $class->from_code(sub { die $error });
is dies { $unavailable->authenticate($conn) }, exact_ref($error);

done_testing;

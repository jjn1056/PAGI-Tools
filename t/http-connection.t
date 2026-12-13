use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;
use PAGI::Test::ConnectionState;

my $bytes = "\x85\xA0\xC3\xA0\xC9";
for my $type (qw(http websocket sse)) {
    my $peer = ['::1', 4242];
    my $scope = { type => $type, headers => [['X-Request-ID', $bytes]], client => $peer, http_version => '2' };
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    is $conn->scope, exact_ref($scope), "$type keeps its own scope";
    is $conn->client, exact_ref($peer), "$type exposes the peer endpoint";
    is $conn->http_version, '2', "$type preserves the protocol version";
    push @{ $scope->{headers} }, ['x-request-id', 'later'];
    my $headers = $conn->headers;
    is $headers->get_single('x-request-id'), $bytes, 'snapshot taken during construction';
    is $conn->headers, exact_ref($headers), 'reader reused for this connection';
    is $conn->headers->get_single('x-request-id'), $bytes, 'later scope change leaves reader alone';
    my $next = PAGI::HTTPConnection->new(scope => $scope);
    is $next->headers->get_single('x-request-id'), undef, 'another connection sees both fields';
}

my $scope = { type => 'http' };
my $conn = PAGI::HTTPConnection->new(scope => $scope);
is $conn->headers->get_all('absent'), [], 'empty headers';
is $conn->client, undef, 'no peer supplied';
is $conn->http_version, '1.1', 'default HTTP version';
is $scope, { type => 'http' }, 'reading leaves the scope untouched';

subtest 'server handles' => sub {
    my $connection = bless {}, 'Local::Connection';
    my $transport = bless {}, 'Local::Transport';
    my $scope = { type => 'http', 'pagi.connection' => $connection };
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    is $conn->connection, exact_ref($connection), 'original connection object';
    is $conn->transport, undef, 'transport is optional';
    $scope->{'pagi.transport'} = $transport;
    is $conn->transport, exact_ref($transport), 'reads the current transport from scope';
};

subtest 'terminal facts follow the current connection handle' => sub {
    my $scope = { type => 'http', 'pagi.connection' => PAGI::Test::ConnectionState->new };
    my $reader = PAGI::HTTPConnection->new(scope => $scope);
    ok !$reader->is_closed;
    is [$reader->disconnect_reason, $reader->disconnect_detail], [undef, undef];
    $reader->connection->_mark_complete;
    ok $reader->is_closed, 'normal completion ends this scope';
    is [$reader->disconnect_reason, $reader->disconnect_detail], [undef, undef];

    $scope->{'pagi.connection'} = PAGI::Test::ConnectionState->new;
    ok !$reader->is_closed, 'a new handle supplies its own state';
    $reader->connection->_mark_disconnected('client_closed', 'tab closed');
    ok $reader->is_closed;
    is [$reader->disconnect_reason, $reader->disconnect_detail], ['client_closed', 'tab closed'];
};

subtest 'connection handles example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/connection-handles.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->get('/')->json, { queued_bytes => undef }, 'queue size unavailable';

    { package Local::EmptyTransport; sub buffered_amount { 0 } }
    my $with_transport = PAGI::Test::Client->new(app => sub {
        my ($scope, $receive, $send) = @_;
        return $app->({ %$scope, 'pagi.transport' => bless({}, 'Local::EmptyTransport') },
            $receive, $send);
    });
    is $with_transport->get('/')->json, { queued_bytes => 0 }, 'empty queue reported as zero';
};

subtest 'request ID example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/request-id.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $res = $client->get('/', headers => [['X-Request-ID', 'abc']]);
    is $res->status, 200, 'one ID accepted';
    is $res->content, "abc\n", 'received ID';
    is $client->get('/')->status, 400, 'missing ID';
    is $client->get('/', headers => [['x-request-id', 'a'], ['x-request-id', 'a']])->status,
        400, 'duplicate ID';
};
done_testing;

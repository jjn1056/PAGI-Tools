use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Request;
use PAGI::Request::BodyStream ();
use PAGI::Test::ConnectionState ();

subtest 'create a live reader only when claimed' => sub {
    my $built = 0;
    my $new = PAGI::Request::BodyStream->can('new');
    no warnings 'redefine';
    local *PAGI::Request::BodyStream::new = sub { ++$built; return $new->(@_) };

    my $req = PAGI::Request->new(scope => {type => 'http', method => 'GET'},
        receive => sub { die 'unexpected receive' });
    is $req->method, 'GET';
    is $built, 0, 'metadata-only access needs no reader';
    my $reader = $req->body_stream;
    isa_ok $reader, ['PAGI::Request::BodyStream'];
    is $built, 1, 'claim creates one reader';
    like dies { $req->body_stream }, qr/already claimed/;
    is $built, 1, 'a second claim creates no reader';
};

my $last = Future->new;
my @events = (
    Future->done({type => 'http.request', more => 1}),
    Future->done({type => 'http.request', body => "\0\xff", more => 1}),
    $last,
);
my $calls = 0;
my $conn = PAGI::Test::ConnectionState->new;
my $req = PAGI::Request->new(scope => {type => 'http', 'pagi.connection' => $conn}, receive => sub {
    ++$calls;
    return shift(@events) // die 'read beyond final event';
});
my $stream = $req->body_stream;
is $calls, 0, 'claiming the stream does not receive';
like dies { $req->body->get }, qr/already claimed/, 'buffering cannot take a claimed stream';
like dies { $req->body_stream }, qr/already claimed/, 'one live consumer';
is $stream->next_chunk->get, "\0\xff", 'skip empty intermediate events and preserve bytes';
is $calls, 2, 'no read-ahead';
my $read = $stream->next_chunk;
ok !$read->is_ready, 'next pull can wait for the client';
like dies { $stream->next_chunk->get }, qr/pending/, 'overlapping pull fails';
is $calls, 3, 'overlap does not call receive again';
$last->done({type => 'http.request', body => '0'});
is $read->get, '0', 'nonempty final chunk is delivered';
$conn->_mark_disconnected('client_closed');
is $stream->next_chunk->get, undef, 'EOF after a later drop';
is $calls, 3, 'the reader remembers the final event locally';
is $stream->next_chunk->get, undef, 'EOF stays terminal';

my $input = Future->new;
my $buffered = PAGI::Request->new(scope => {type => 'http'}, receive => sub { $input });
my $body = $buffered->body;
like dies { $buffered->body_stream }, qr/already claimed/, 'pending buffered read owns stream';
$input->done({type => 'http.request', body => 'abc'});
is $body->get, 'abc', 'buffer still receives original bytes';
like dies { $buffered->body_stream }, qr/already claimed/, 'completed buffered read owns stream';

my @failure = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'extra');
my @truncated = (Future->done({type => 'http.request', body => 'part', more => 1}), Future->fail(@failure));
my $partial = PAGI::Request->new(scope => {type => 'http'}, receive => sub {
    die 'read after disconnect' unless @truncated;
    return shift @truncated;
})->body_stream;
is $partial->next_chunk->get, 'part', 'partial stream delivers its bytes';
for (1..2) {
    is [$partial->next_chunk->failure], \@failure, 'preserves the reason without a connection';
}

my @empty_then_lost = ({type => 'http.request', more => 1}, {type => 'http.disconnect'});
my $lost = PAGI::Request->new(scope => {type => 'http'}, receive => sub {
    Future->done(shift @empty_then_lost)
})->body_stream;
like dies { $lost->next_chunk->get }, qr/Incomplete HTTP body/, 'empty intermediate event does not complete the body';
my $empty = PAGI::Request->new(scope => {type => 'http'}, receive => sub {
    Future->done({type => 'http.request', body => '', more => 0})
})->body_stream;
is $empty->next_chunk->get, undef, 'empty final event signals EOF';

my $pending = Future->new;
my $pulls = 0;
my $cancelled = PAGI::Request->new(scope => {type => 'http'}, receive => sub {
    ++$pulls;
    return $pending;
})->body_stream;
$cancelled->next_chunk->cancel;
ok $pending->is_cancelled, 'cancelling a pull cancels receive';
ok $cancelled->next_chunk->is_cancelled, 'cancelled stream stays cancelled';
is $pulls, 1, 'no receive after cancellation';

subtest 'digest example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/request/digest.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->post('/', body => 'abc')->content,
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
        'SHA-256 of uploaded bytes';
    my $arrival = Future->new;
    my @notices;
    local $SIG{__WARN__} = sub { push @notices, @_ };
    my $work = $app->({type => 'http'}, sub { $arrival }, sub { die 'response after disconnect' });
    $arrival->fail(@failure);
    is [$work->failure], \@failure, 'handler propagates the disconnect without sending a digest';
    is \@notices, [], 'the server handles ordinary departures';
    my $broken = $app->({type => 'http'}, sub { Future->fail('receive broke') }, sub { die 'unexpected send' });
    like dies { $broken->get }, qr/receive broke/, 'handler propagates unrelated failures';
};
done_testing;

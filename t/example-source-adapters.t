use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Test::Client;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
$SIG{ALRM} = sub { die "example test timed out\n" };
alarm 30;

use Future::IO;
use JSON::MaybeXS qw(decode_json);
my $app = do './examples/response/stream-source.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my @log;
local $SIG{__WARN__} = sub { push @log, @_ };
for my $path (qw(/feed /feed-10s)) {
    my $deadline = Future->new;
    no warnings 'redefine';
    local *Future::IO::sleep = sub { $deadline };
    my $stream = $client->stream($path);
    like $stream->receive_chunk, qr/Following/;
    like $client->get('/publish?message=hi+%26+hello&other=ignored')->content, qr/to 1 follower/;
    is $stream->receive_chunk, "hi & hello\n";
    if ($path eq '/feed') { $stream->close } else { $deadline->done }
    ok $stream->is_closed;
    is [splice @log], ["feed ended: disconnected\n"];
}

{
    package Example::Export;
    sub app { do './examples/response/ndjson.pl' or die $@ || $! }
}
my $export = PAGI::Test::Client->new(app => Example::Export::app());
is $export->get('/array')->content, "{\"id\":1}\n{\"id\":2}\n";
{
    no warnings 'redefine';
    local *Future::IO::sleep = sub { Future->done };
    for my $path (qw(/people /sorted)) {
        my @lines = split /\n/, $export->get($path)->content;
        is [map { decode_json($_)->{id} } @lines], [1,2,3];
        like $lines[0], qr/^\{"city":/ if $path eq '/sorted';
        is [splice @log], ["people ended: finished\n"];
    }
}
like $export->stream('/broken')->response->exception, qr/encountered|encode|CODE/i;
is \@log, ["broken ended: failed\n"];

alarm 0;
done_testing;

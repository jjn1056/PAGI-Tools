use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Test::Client;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
$SIG{ALRM} = sub { die "example test timed out\n" };
alarm 30;

use Digest::SHA qw(sha256_base64);
use JSON::MaybeXS qw(decode_json);
use Future::IO;
my $app = do './examples/response/stream.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
my @log;
local $SIG{__WARN__} = sub { push @log, @_ };

subtest 'two subscriptions to the same feed, one manual and one piped' => sub {
    my $a = $client->stream('/manual');
    my $b = $client->stream('/feed');
    my $greeting = $b->receive_chunk;
    is $a->receive_chunk, $greeting;
    like $client->get('/publish?message=first')->content, qr/to 2 follower/;
    is $_->receive_chunk, "first\n" for $a, $b;
    $a->close;
    like $client->get('/publish?message=second')->content, qr/to 1 follower/;
    is $b->receive_chunk, "second\n";
    $b->close;
    is [splice @log], [("feed ended: disconnected\n") x 2];
};

is $client->get('/batch')->content, "one\ntwo\nthree\n";
is $client->get('/combined')->content, "first\nsecond\n";
is [splice @log], ["first ended: finished\n", "second ended: finished\n"];

subtest 'both readers and the second acquisition can fail' => sub {
    my $open = ReportPart->can('open') or return fail 'missing ReportPart';
    my $read = ReportPart->can('next_chunk');
    no warnings qw(once redefine);
    for my $case ('read first', 'read second', 'open second') {
        local *ReportPart::open = sub {
            die "$case\n" if $case eq "open $_[1]";
            return $open->(@_);
        };
        local *ReportPart::next_chunk = sub {
            return Future->fail("$case\n") if $case eq "read $_[0]{name}";
            return $read->(@_);
        };
        my $res = $client->stream('/combined')->response;
        is $res->exception, "$case\n";
        my @expected = ('first', ($case eq 'open second' ? () : 'second'));
        is [splice @log], [map { "$_ ended: failed\n" } @expected], 'release only acquired parts';
    }
};

subtest 'one failed batch send still waits for its sibling' => sub {
    my (@sends, $call);
    my $slow = PAGI::Test::Client->new(app => sub {
        my ($scope, $receive, $send) = @_;
        return $call = $app->($scope, $receive, async sub {
            my ($event) = @_;
            await $send->($event);
            if ($event->{more}) {
                push @sends, Future->new;
                await $sends[-1];
            }
        });
    });
    my $stream = $slow->stream('/batch');
    is scalar @sends, 3 or return;
    $sends[0]->fail("audit failed\n");
    ok !$call->is_ready && !$sends[1]->is_ready;
    $_->done for @sends[1,2];
    is scalar $call->failure, "audit failed\n";
};

my $file = $client->get('/download');
open my $fh, '<:raw', './examples/response/stream.pl' or die $!;
my $bytes = do { local $/; <$fh> };
is $file->content, $bytes;
is $file->trailer('x-body-length'), length $bytes;
is $file->trailer('content-digest'), 'sha-256=:' . sha256_base64($bytes) . '=:';

{
    no warnings 'redefine';
    my $deadline = Future->new;
    local *Future::IO::sleep = sub { $_[1] == 10 ? $deadline : Future->done };
    my $timed = $client->stream('/feed-10s');
    like $timed->receive_chunk, qr/Following/;
    $deadline->done;
    ok $timed->is_closed;
    is $timed->response->disconnect_reason, 'app_abort';
    is [splice @log], ["feed ended: disconnected\n"];
    like $client->get('/count')->content, qr/Line 1.*Line 3/s;
    is [map { decode_json($_)->{id} } split /\n/, $client->get('/events')->content], [1,2,3];
}

{
    package Example::Cursor;
    sub app { do './examples/response/ndjson-source.pl' or die $@ || $! }
}
my $cursor = PAGI::Test::Client->new(app => Example::Cursor::app());
my $lines = $cursor->get('/bytes');
is $lines->content, "{\"id\":1}\n{\"id\":2}\n", 'preformatted bytes, no extra JSON quoting';
is [splice @log], ["bytes ended: finished\n"];
{
    no warnings 'redefine';
    local *Future::IO::sleep = sub { Future->done };
    for my $path (qw(/people /sorted)) {
        my @lines = split /\n/, $cursor->get($path)->content;
        is [map { decode_json($_)->{id} } @lines], [1,2,3];
        like $lines[0], qr/^\{"city":/ if $path eq '/sorted';
        is [splice @log], ["people ended: finished\n"];
    }
}
like $cursor->stream('/broken')->response->exception, qr/encountered|encode|CODE/i;
is \@log, ["items ended: failed\n"];

alarm 0;
done_testing;

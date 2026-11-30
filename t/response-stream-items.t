use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;

use PAGI::Response::Stream;
use PAGI::Response::Stream::Items;
use PAGI::Test::ConnectionState;

{
    package Local::Items;    # a source of items; close is optional, so it is in a subclass
    sub new { my ($class, %args) = @_; return bless { calls => 0, closed => 0, %args }, $class }
    sub next_item {
        my ($self) = @_;
        $self->{calls}++;
        die "cursor lost\n" if $self->{dies_at} && $self->{calls} == $self->{dies_at};
        my $item = shift @{ $self->{items} };
        return $item unless $self->{futures};
        return $self->{pending} = Future->new if $self->{gate} && $self->{calls} == $self->{gate};
        return Future->done($item);
    }

    package Local::ClosingItems;
    use parent -norequire, 'Local::Items';
    sub close { my ($self, @given) = @_; $self->{closed}++; $self->{given} = [@given]; return $self->{close_returns} }
}

my @formatted;
my $format = sub { push @formatted, $_[0]; return "<$_[0]>" };

# Every chunk a source of chunks gives, until undef.
sub chunks {
    my ($source) = @_;
    my @chunks;
    while (defined(my $chunk = $source->next_chunk->get)) { push @chunks, $chunk }
    return \@chunks;
}

# Calls a stream with this body, a connection and a $send that records.
sub recorded {
    my ($body, $connection) = @_;
    my @sent;
    my $call = PAGI::Response::Stream->new(body => $body)->call(
        { type => 'http', method => 'GET', 'pagi.connection' => $connection // PAGI::Test::ConnectionState->new },
        sub { Future->new }, sub { push @sent, $_[0]; Future->done });
    return ($call, \@sent);
}

subtest 'next_chunk: the next item, formatted; undef at the end' => sub {
    @formatted = ();
    my $source = Local::Items->new(items => ['a', 0, '', 'b']);
    my $items = PAGI::Response::Stream::Items->new(source => $source, format => $format);
    isa_ok $items->next_chunk, 'Future';
    is chunks($items), ['<0>', '<>', '<b>'], 'each item after it, formatted: 0 and the empty string are items';
    is \@formatted, ['a', 0, '', 'b'], 'format is called with each item, once, in order, and not for the end';
    is $source->{calls}, 5, 'the source was asked until it gave undef';

    is chunks(PAGI::Response::Stream::Items->new(source => Local::Items->new(items => ['a', 'b'], futures => 1), format => $format)), ['<a>', '<b>'],
        'next_item may return Futures: each is waited for, and one of undef is the end';
    is chunks(PAGI::Response::Stream::Items->new(source => Local::Items->new(items => ['a', undef, 'c']), format => $format)), ['<a>'],
        'undef is the end, so an item cannot be undef';

    my $waiting = Local::Items->new(items => ['a'], futures => 1, gate => 1);
    my $chunk = PAGI::Response::Stream::Items->new(source => $waiting, format => $format)->next_chunk;
    ok !$chunk->is_ready, 'an item still to come: the chunk waits for it';
    $waiting->{pending}->done('late');
    is $chunk->get, '<late>', 'and is its item, formatted';
    $waiting = Local::Items->new(items => ['a'], futures => 1, gate => 1);
    $chunk = PAGI::Response::Stream::Items->new(source => $waiting, format => $format)->next_chunk;
    $chunk->cancel;
    ok $waiting->{pending}->is_cancelled, "cancelling the chunk cancels the source's Future";

    is(PAGI::Response::Stream::Items->new(source => Local::Items->new(items => ['a'], dies_at => 1), format => $format)->next_chunk->failure,
        "cursor lost\n", 'a source that dies: the chunk fails with its error');
    is(PAGI::Response::Stream::Items->new(source => Local::Items->new(items => ['a']), format => sub { die "bad item\n" })->next_chunk->failure,
        "bad item\n", 'a format that dies: the same');
};

subtest "close: passed on, with the outcome, to a source that has one" => sub {
    my $source = Local::ClosingItems->new(items => [], close_returns => 'theirs');
    my $items = PAGI::Response::Stream::Items->new(source => $source, format => $format);
    is $items->close('failed'), 'theirs', "returns what the source's close returns (a Future, say)";
    is [$source->{closed}, $source->{given}], [1, ['failed']], 'the source is closed once, told the outcome';
    my $plain = Local::Items->new(items => []);
    is [PAGI::Response::Stream::Items->new(source => $plain, format => $format)->close('finished')], [], 'a source with no close: nothing is called';
};

subtest 'new: an item source and a formatter' => sub {
    my $at = qr/ at \Q${\ __FILE__}\E line/;
    my $source = Local::Items->new(items => []);
    like dies { PAGI::Response::Stream::Items->new(format => $format) }, qr/\Asource must be a source of items: an object with a next_item method$at/, 'no source';
    like dies { PAGI::Response::Stream::Items->new(source => [1], format => $format) }, qr/\Asource must be a source of items: /, 'an array';
    like dies { PAGI::Response::Stream::Items->new(source => bless({}, 'Local::Nothing'), format => $format) }, qr/\Asource must be a source of items: /,
        'an object with no next_item';
    like dies { PAGI::Response::Stream::Items->new(source => $source) }, qr/\Aformat must be code that makes an item into bytes, .+$at/, 'no format';
    like dies { PAGI::Response::Stream::Items->new(source => $source, format => 'json') }, qr/\Aformat must be code /, 'a format that is not code';
};

subtest "as a stream's body: it is a source of chunks like any other" => sub {
    my $source = Local::ClosingItems->new(items => ['a', 'b']);
    my ($call, $sent) = recorded(PAGI::Response::Stream::Items->new(source => $source, format => $format));
    is [map { $_->{body} // 'start' } @$sent], ['start', '<a>', '<b>', ''], 'the start with the first item, a body event an item, then the end';
    is [$call->is_done, $source->{closed}, $source->{given}], [1, 1, ['finished']], 'closed once: finished';

    my $connection = PAGI::Test::ConnectionState->new;
    my $left = Local::ClosingItems->new(items => ['a', 'b', 'c'], futures => 1, gate => 2);
    ($call, $sent) = recorded(PAGI::Response::Stream::Items->new(source => $left, format => $format), $connection);
    $connection->_mark_disconnected('client_closed');
    ok $left->{pending}->is_cancelled, "the client leaves: the Future the item source returned is cancelled";
    is [$call->is_done, scalar @$sent, $left->{calls}, $left->{closed}, $left->{given}], [1, 2, 2, 1, ['disconnected']],
        'nothing more is sent, it is not asked again, and it is closed once: disconnected';

    my $early = Local::ClosingItems->new(items => ['a'], dies_at => 1);
    ($call, $sent) = recorded(PAGI::Response::Stream::Items->new(source => $early, format => $format));
    is [$call->failure, scalar @$sent, $early->{given}], ["cursor lost\n", 0, ['failed']], 'it dies before its first item: nothing was sent, and it is closed: failed';
    my $bad = Local::ClosingItems->new(items => ['a', 'b']);
    my $n = 0;
    ($call, $sent) = recorded(PAGI::Response::Stream::Items->new(source => $bad, format => sub { $n++ ? die "bad item\n" : 'ok' }));
    is [$call->failure, scalar @$sent, $bad->{given}], ["bad item\n", 2, ['failed']], 'the format dies on a later item: what was sent stays sent; failed';

    my $gone = PAGI::Test::ConnectionState->new;
    $gone->_mark_disconnected('client_closed');
    my $never = Local::ClosingItems->new(items => ['a']);
    ($call) = recorded(PAGI::Response::Stream::Items->new(source => $never, format => $format), $gone);
    is [$never->{calls}, $never->{closed}, $never->{given}], [0, 1, ['disconnected']], 'the client had gone before it began: never asked, closed once: disconnected';

    my $plain = Local::Items->new(items => ['a']);
    is warnings { ($call) = recorded(PAGI::Response::Stream::Items->new(source => $plain, format => $format)) }, [], 'an item source with no close: nothing warned';
    ok $call->is_done && !$plain->{closed}, 'and the stream ends as any other';
};

done_testing;

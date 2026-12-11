use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Response::Stream::Producer;
use PAGI::Response::NDJSON;
use PAGI::Test::ConnectionState;

{
    package Local::Writer;
    sub write_item {
        my ($self, $item) = @_;
        push @{ $self->{items} }, $item;
        return delete($self->{gate}) // Future->done;
    }

    package Local::Cursor;
    sub next_item { shift @{ $_[0]{items} } }

    package Local::ClosableCursor;
    use parent -norequire, 'Local::Cursor';
    sub close {
        my ($self, $outcome) = @_;
        push @{ $self->{outcomes} }, $outcome;
        return $self->{closing};
    }
}

my $class = 'PAGI::Response::Stream::Producer';
my $gate = Future->new;
my $writer = bless { gate => $gate }, 'Local::Writer';
my $code = $class->from_code(sub { $_[0]->write_item('callback') });
is $code->produce($writer), exact_ref($gate), 'produce returns the callback Future';
$gate->done;

$writer->{gate} = $gate = Future->new;
my $work = $class->from_items(['first', 'second'])->produce($writer);
is $writer->{items}, ['callback', 'first'], 'the next item waits for the first write';
ok !$work->is_ready, 'the producer waits too';
$gate->done;
ok $work->is_done, 'production finishes after the writes';
is $writer->{items}, ['callback', 'first', 'second'], 'second item delivered';

my $cursor = bless { items => [], closing => Future->new }, 'Local::ClosableCursor';
my $closable = $class->from_items($cursor);
my $plain = $class->from_items(bless { items => [] }, 'Local::Cursor');
is ref($closable), ref($plain), 'cursor adapters share one implementation';
ok lives { $plain->close('finished') }, 'a plain cursor needs no cleanup';
is $closable->close('disconnected'), exact_ref($cursor->{closing}), 'delegates the cleanup Future';
is $cursor->{outcomes}, ['disconnected'], 'forwards the outcome once';
$cursor->{closing}->done;

# The adapter's close Future also belongs to the serving application.
$cursor = bless { items => ['row'], closing => Future->new }, 'Local::ClosableCursor';
my $response = PAGI::Response::NDJSON->new(items => $cursor);
my $call = $response->call(
    { type => 'http', method => 'GET', 'pagi.connection' => PAGI::Test::ConnectionState->new },
    sub { Future->new }, sub { Future->done },
);
is $cursor->{outcomes}, ['finished'], 'the item producer passes on the final send outcome';
ok !$call->is_ready, 'the response waits for cursor cleanup';
$cursor->{closing}->done;
ok $call->is_done, 'cleanup completes the request';

done_testing;

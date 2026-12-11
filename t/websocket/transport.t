use v5.24;
use warnings;
use Test2::V0;
use PAGI::WebSocket;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope);
{
    package Local::Buffer;
    sub buffered_amount { return 12 }
}
{
    package Local::Watermarks;
    our @ISA = ('Local::Buffer');
    sub high_water_mark { return 10 }
    sub low_water_mark { return 4 }
    sub on_high_water { $_[0]{high} = $_[1] }
    sub on_drain { $_[0]{drain} = $_[1] }
}
for my $transport (undef, bless({}, 'Local::Buffer'), bless({}, 'Local::Watermarks')) {
    my $ws = PAGI::WebSocket->new(scope => ws_scope('pagi.transport' => $transport),
        receive => sub {die}, send => sub {die});
    my $marks = $transport && $transport->can('high_water_mark');
    is $ws->buffered_amount, $transport ? 12 : 0;
    is $ws->high_water_mark, $marks ? 10 : undef;
    is $ws->low_water_mark, $marks ? 4 : undef;
    is $ws->is_writable, $marks ? 0 : 1;
    my $cb = sub {};
    $ws->on_high_water($cb)->on_drain($cb);
    is [$transport->{high}, $transport->{drain}], [$cb, $cb] if $marks;
    $ws->connection->_mark_complete;
}
done_testing;

use v5.24;
use warnings;
use Test2::V0;
use PAGI::WebSocket;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope);
use PAGITest::SSE qw(sse_scope);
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
for my $case (
    ['PAGI::WebSocket', \&ws_scope, 'accept', 'send_text'],
    ['PAGI::SSE', \&sse_scope, 'start', 'send'],
) {
    my ($class, $scope, $start, $send) = @$case;
    subtest "$class uses the transport from the scope" => sub {
        ok !$class->can($_), "no $_ shortcut"
            for qw(buffered_amount high_water_mark low_water_mark on_high_water on_drain is_writable);

        for my $transport (undef, bless({}, 'Local::Buffer'), bless({}, 'Local::Watermarks')) {
            my $request = $scope->();
            $request->{'pagi.transport'} = $transport if $transport;
            my $helper = $class->new(scope => $request, receive => sub { die }, send => sub { Future->done });
            if ($transport) {
                ref_is $helper->transport, $transport;
                is $helper->transport->buffered_amount, 12;
            } else {
                is $helper->transport, undef;
            }
            $helper->$start->get;
            ok $helper->$send('hello')->is_done;
            $helper->connection->_mark_complete;
        }
    };
}
done_testing;

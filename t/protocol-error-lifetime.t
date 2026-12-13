use v5.24;
use warnings;
use Test2::V0;
use Future;
use Scalar::Util qw(weaken);
use PAGI::Test::ConnectionState;
use PAGI::WebSocket;
use PAGI::SSE;

package Local::Connection {
    use parent 'PAGI::Test::ConnectionState';
    sub on_end {
        my ($self, $callback) = @_;
        ++$self->{registrations};
        $self->SUPER::on_end($callback);
    }
}

for my $case (['PAGI::WebSocket', 'websocket', 'accept'], ['PAGI::SSE', 'sse', 'start']) {
    my ($class, $type, $open) = @$case;
    my $new = sub {
        my ($conn) = @_;
        return $class->new(
            scope => { type => $type, 'pagi.connection' => $conn },
            receive => sub { die 'unexpected read' },
            send => sub {
                return Future->fail("write failed\n") if $_[0]{type} eq "$type.send";
                return Future->done;
            },
        );
    };

    subtest "$type cleanup does not keep an unused helper alive" => sub {
        my $conn = Local::Connection->new;
        my $weak;
        {
            my $stream = $new->($conn);
            weaken($weak = $stream);
            $stream->on_error(sub {});
        }
        is $weak, undef;
        $conn->_mark_complete;
    };

    for my $end (qw(complete disconnect)) {
        subtest "$type installs one observer and releases captured helpers on $end" => sub {
            my $conn = Local::Connection->new(websocket => $type eq 'websocket');
            my $weak;
            {
                my $stream = $new->($conn);
                weaken($weak = $stream);
                is $conn->{registrations} // 0, 0, 'no observer at construction';
                $stream->$open->get;
                ok !$stream->try_send_json(1)->get;
                is $conn->{registrations} // 0, 0, 'no observer after an unhandled error';

                my @called;
                my $first = sub {
                    push @called, 'first';
                    $stream->on_error(sub { push @called, 'later' });
                };
                is $stream->on_error($first), exact_ref($stream);
                $stream->on_error(sub { push @called, 'second' });
                is $conn->{registrations}, 1;
                ok !$stream->try_send_json(2)->get;
                is \@called, [qw(first second)], 'new handlers start with the next failure';

                @called = ();
                ok !$stream->try_send_json(3)->get;
                is \@called, [qw(first second later)];

                if ($end eq 'complete') { $conn->_mark_complete }
                else { $conn->_mark_disconnected('client_closed') }
                $stream->on_error(sub { $stream->path });
                is $conn->{registrations}, 1, 'late registration ignored';
            }
            is $weak, undef, 'no cycle through either callback';
        };
    }
}

done_testing;

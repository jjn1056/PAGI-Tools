use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Test::ConnectionState;

plan skip_all => 'examples require Perl 5.40' if $] < 5.040;
my $app = do './examples/response/stream.pl' or die $@ || $!;

# Hold each body send separately, as middleware could do after forwarding it.
sub stream {
    my ($path) = @_;
    my $conn = PAGI::Test::ConnectionState->new;
    my @writes;
    my $call = $app->({type => 'http', path => $path, 'pagi.connection' => $conn},
        sub { die 'unexpected read' }, sub {
            my ($event) = @_;
            if ($event->{type} eq 'http.response.start') {
                $conn->_mark_response_started;
                return Future->done;
            }
            push @writes, Future->new;
            return $writes[-1];
        });
    return ($call, $conn, \@writes);
}

my @left = ("lost peer\n", 'pagi.disconnected', 'client_closed', 'extra detail');
my @audit = ("audit failed\n", 'storage', 42);
for my $failed (0, 1) {
    subtest "the whole batch settles before reporting a failure (audit failed=$failed)" => sub {
        my ($call, $conn, $writes) = stream('/batch');
        is scalar @$writes, 3 or return;
        $conn->_mark_disconnected('client_closed');
        $writes->[0]->fail(@left);
        $failed ? $writes->[1]->fail(@audit) : $writes->[1]->done;
        ok !$call->is_ready, 'the third write still owns its work';
        $writes->[2]->done;
        is [$call->failure], $failed ? \@audit : \@left;
        is scalar @$writes, 3, 'no automatic final send';
    };
}

for my $path (qw(/manual /feed)) {
    subtest "$path owns the subscription through a failed greeting" => sub {
        my ($reads, @closed);
        my $cleanup = Future->new;
        no warnings qw(redefine once);
        my $read = Feed::Subscription->can('next_chunk');
        my $close = Feed::Subscription->can('close');
        local *Feed::Subscription::next_chunk = sub { ++$reads; return $read->(@_) };
        local *Feed::Subscription::close = sub {
            push @closed, $_[1];
            $close->(@_)->get;
            return $cleanup;
        };
        my ($call, $conn, $writes) = stream($path);
        is scalar @$writes, 1 or return;
        $conn->_mark_disconnected('client_closed');
        is \@closed, [], 'let the pending send settle first';
        like warnings { $writes->[0]->fail(@left) }, [qr/feed ended: disconnected/];
        is \@closed, ['disconnected'];
        ok !$call->is_ready, 'await subscription cleanup';
        $cleanup->done;
        is [$call->failure], \@left;
        is $reads, 1, 'no pull after the interrupted write';
    };
}

done_testing;

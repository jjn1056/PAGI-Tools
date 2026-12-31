use v5.24;
use warnings;
use Test2::V0;
use File::Temp qw(tempfile);
use Future;
use PAGI::App::WrapPSGI;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;

package Local::Body {
    sub new { bless { chunks => ['', '0', "\xFF"], reads => 0, closes => 0 }, shift }
    sub getline {
        my ($self) = @_;
        die "need scalar context\n" if wantarray;
        ++$self->{reads};
        die $self->{read_error} if $self->{read_error};
        return shift @{ $self->{chunks} };
    }
    sub close {
        my ($self, @args) = @_;
        ++$self->{closes};
        $self->{close_args} = \@args;
        die $self->{close_error} if $self->{close_error};
    }
}

sub triple { [200, ['Content-Type' => 'application/octet-stream'], $_[0]] }

sub serve {
    my ($app, $send, $connection) = @_;
    my $scope = { type => 'http', method => 'GET', path => '/', headers => [],
        'pagi.connection' => $connection // PAGI::Test::ConnectionState->new };
    return PAGI::App::WrapPSGI->new(psgi_app => $app)->call(
        $scope, sub { Future->done({type => 'http.request'}) }, $send);
}

subtest 'a pending send holds back the next read' => sub {
    for my $end (qw(success failure disconnect)) {
        my $body = Local::Body->new;
        my $conn = PAGI::Test::ConnectionState->new;
        my $gate = Future->new;
        my @chunks;
        my $call = serve(sub { triple($body) }, sub {
            my ($event) = @_;
            return Future->done unless $event->{type} eq 'http.response.body';
            push @chunks, $event->{body};
            return @chunks == 1 ? $gate : Future->done;
        }, $conn);
        ok !$call->is_ready, "$end waits";
        is [$body->{reads}, $body->{closes}, \@chunks], [2, 0, ['0']];
        if ($end eq 'success') {
            $gate->done;
            $call->get;
            is join('', @chunks), "0\xFF";
            is $body->{reads}, 4, 'read through EOF';
        } elsif ($end eq 'failure') {
            my $error = bless {}, 'Local::SendError';
            $gate->fail($error);
            is dies { $call->get }, exact_ref($error);
            is $body->{reads}, 2;
        } else {
            $conn->_mark_disconnected('client_closed');
            $gate->fail("Client left\n", 'pagi.disconnected', 'client_closed');
            is [($call->failure)[1,2]], ['pagi.disconnected', 'client_closed'];
            is $body->{reads}, 2;
        }
        is [$body->{closes}, $body->{close_args}], [1, []], "$end closes once without arguments";
    }
};

subtest 'no reads after a disconnect during the application' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $body = Local::Body->new;
    serve(sub {
        $conn->_mark_disconnected('client_closed');
        return triple($body);
    }, sub { die 'sent after disconnect' }, $conn)->get;
    is [$body->{reads}, $body->{closes}], [0, 1];
};

subtest 'a first read failure closes without starting a response' => sub {
    my $body = Local::Body->new;
    $body->{read_error} = bless {}, 'Local::ReadError';
    my $call = serve(sub { triple($body) }, sub { die 'unexpected send' });
    is dies { $call->get }, exact_ref($body->{read_error});
    is $body->{closes}, 1;
};

subtest 'a handle passed to the responder belongs to the adapter' => sub {
    my $body = Local::Body->new;
    my $error = bless {}, 'Local::CallbackError';
    $body->{close_error} = "close failed\n";
    my @sent;
    my $send = sub { push @sent, $_[0]; Future->done };
    my $call = serve(sub { sub { $_[0]->(triple($body)); die $error } }, $send);
    is dies { $call->get }, exact_ref($error);
    is [$body->{reads}, $body->{closes}], [0, 1];

    my $other = Local::Body->new;
    my $bad = serve(sub { [200, ['Content-Type'], $other] }, $send);
    like dies { $bad->get }, qr{headers require name/value pairs};
    is [$other->{reads}, $other->{closes}], [0, 1];
    is \@sent, [];
};

subtest 'a native read error cannot finish a download as a success' => sub {
    # On Unix a directory can often be opened as a file, but reading fails.
    open my $probe, '<:raw', '.' or plan skip_all => 'cannot open a directory as a file';
    read($probe, my $byte, 1);
    plan skip_all => 'directory reads do not signal an error here' unless $probe->error;
    open my $fh, '<:raw', '.' or die $!;
    my @sent;
    my $call = serve(sub { triple($fh) }, sub { push @sent, $_[0]; Future->done });
    like dies { $call->get }, qr/read PSGI response body/;
    is \@sent, [];
    ok !defined fileno($fh), 'closed after read failure';
};

subtest 'native filehandles work directly and through a callback' => sub {
    my $bytes = ("0\x00\x85\xA0\xC3\xA0\xC9" x 20000) . 'end';
    for my $callback (0, 1) {
        my ($fh) = tempfile(UNLINK => 1);
        binmode $fh, ':raw' or die $!;
        print {$fh} $bytes or die $!;
        seek $fh, 0, 0 or die $!;
        my $app = PAGI::App::WrapPSGI->new(psgi_app => sub {
            return sub { $_[0]->(triple($fh)) } if $callback;
            return triple($fh);
        });
        my $res = PAGI::Test::Client->new(app => $app)->get('/');
        is $res->status, 200;
        ok $res->content eq $bytes, 'all bytes including the last short read';
        ok !defined fileno($fh), 'closed before the app completes';
    }
};

done_testing;

use v5.24;
use warnings;
use File::Basename qw(dirname);
use File::Spec;
use Future::AsyncAwait;
use Future::Interest;
use Future::IO;
use Future::IO::Impl::IOAsync;  # waitpid
use PAGI::Lifespan;
use PAGI::Response::File;
use PAGI::Response::JSON;
use PAGI::SSE;

my $dir = dirname(File::Spec->rel2abs(__FILE__));
require "$dir/Batch.pm";
my $page = PAGI::Response::File->new(path => "$dir/index.html");
my ($current, $serial);

# The display owns its deadline. The worker owns the transaction.
async sub watch {
    my ($job, $sse, $short) = @_;
    my $display = Future::Interest->new(until => $sse->connection->end_future);
    my $view = $display->observe($job->{work});
    my $timer = $short && !$view->is_ready
        ? Future::IO->sleep(2)->on_ready(sub { $display->withdraw })
        : undef;

    ++$job->{state}{waiting};
    my @rows = eval { await $view };
    my $error = $@;
    --$job->{state}{waiting};
    $timer->cancel if $timer && !$timer->is_ready;
    die scalar $timer->failure if $timer && $timer->is_failed;

    return unless $sse->is_started;
    if ($error) {
        die $error unless $job->{work}->is_failed;
        await $sse->send_event(event => 'failed', data => $job->{state}{status});
    } elsif ($display->was_withdrawn($view)) {
        await $sse->send_event(event => 'withdrawn', data => 'Stopped waiting after 2 seconds.');
    } else {
        await $sse->send_event(event => 'result', data => \@rows);
    }
}

async sub stream {
    my ($sse) = @_;
    my ($id, $short) = $sse->path =~ m{\A/watch/([0-9]+)(/short)?\z};
    my $job = $current;
    await $sse->start;
    return unless $sse->is_started;
    if ($job && defined $id && $id == $job->{state}{id}) {
        await $sse->send_event(event => 'joined', data => "$id");
        await watch($job, $sse, $short) if $sse->is_started;
    } else {
        await $sse->send_event(event => 'stale', data => 'This batch is no longer available.');
    }
    await $sse->close if $sse->is_started;
}

my $app = sub {
    my ($scope, $receive, $send) = @_;
    return Future->done unless $scope->{'pagi.connection'}->is_connected;
    if ($scope->{type} eq 'sse') {
        return stream(PAGI::SSE->new(scope => $scope, receive => $receive, send => $send));
    }
    die "HTTP or SSE only\n" unless $scope->{type} eq 'http';
    my ($method, $path) = @$scope{qw(method path)};
    return $page->call(@_) if $method eq 'GET' && $path eq '/';

    my ($status, $data) = (404, { error => 'Not found' });
    if ($method eq 'GET' && $path eq '/state') {
        ($status, $data) = (200, $current ? $current->{state} : { status => 'idle' });
    } elsif ($method eq 'POST' && $path =~ m{\A/run/(sales|empty|fail)\z}) {
        my $busy = $current && !$current->{work}->is_ready;
        $current = Batch::start(++$serial, $1) unless $busy;
        ($status, $data) = ($busy ? 409 : 202, $current->{state});
    }
    return PAGI::Response::JSON->new(
        status => $status, content => $data, headers => [['cache-control', 'no-store']],
    )->call(@_);
};

PAGI::Lifespan->wrap($app, shutdown => async sub {
    # Batch already logs failures. Wait for the child to be reaped.
    await Future->wait_all($current->{work}) if $current;
});

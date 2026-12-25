use v5.24;
use warnings;
use File::Basename qw(dirname);
use File::Spec;
use Future::AsyncAwait;
use Future::Ready qw(select_ready);
use Future::IO;
use Future::IO::Impl::IOAsync;  # waitpid
use PAGI::Lifespan;
use PAGI::Response::File;
use PAGI::Response::JSON;
use PAGI::SSE;
use PAGI::Utils qw(app_home);

# The worker code stays beside this script even when PAGI_HOME moves the page.
my $dir = dirname(File::Spec->rel2abs(__FILE__));
require "$dir/Batch.pm";
my $page = PAGI::Response::File->new(path => app_home(__FILE__, 'index.html'));
my ($current, $serial);

# The display owns its deadline. The worker owns the transaction.
async sub watch {
    my ($job, $sse, $short) = @_;
    my $work = $job->{work};
    my $wait = select_ready($work,
        owned   => [$sse->connection->end_future],
        timeout => $short && !$work->is_ready ? Future::IO->sleep(2) : undef,
    );
    ++$job->{state}{waiting};
    $wait->on_ready(sub { --$job->{state}{waiting} });

    my @ready = await $wait;
    return unless $sse->is_started;
    if (!@ready) {
        await $sse->send_text('Stopped waiting after 2 seconds.', event => 'withdrawn');
    } elsif ($work->is_failed) {
        await $sse->send_text($job->{state}{status}, event => 'failed');
    } else {
        await $sse->send_json([$work->get], event => 'result');
    }
}

async sub stream {
    my ($sse) = @_;
    my ($id, $short) = $sse->path =~ m{\A/watch/([0-9]+)(/short)?\z};
    my $job = $current;
    await $sse->start;
    return unless $sse->is_started;
    if ($job && defined $id && $id == $job->{state}{id}) {
        await $sse->send_text($id, event => 'joined');
        await watch($job, $sse, $short) if $sse->is_started;
    } else {
        await $sse->send_text('This batch is no longer available.', event => 'stale');
    }
    await $sse->close;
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
        status => $status, content => $data, headers => ['Cache-Control' => 'no-store'],
    )->call(@_);
};

PAGI::Lifespan->wrap($app, shutdown => async sub {
    # Batch already logs failures. Wait for the child to be reaped.
    await select_ready($current->{work}) if $current;
});

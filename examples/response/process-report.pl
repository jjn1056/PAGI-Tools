#!/usr/bin/env perl
# pagi-server -Ilib --app examples/response/process-report.pl --port 5000
# curl -N http://localhost:5000/reports/ticker   # leave with Ctrl-C
# curl http://localhost:5000/reports/bulk
use v5.40;
use Future::IO;
use Future::IO::Impl::IOAsync;     # a backend with waitpid support
use PAGI::Response::Stream;
use PAGI::Response::Text;

# Only these two commands can run. No part of the URL becomes program text.
my %commands = (
    ticker => [$^X, '-e', '$| = 1; for (1..60) { print "tick $_\n"; sleep 1 }'],
    bulk   => [$^X, '-e', 'print "row $_\n" for 1..2000'],
);

package ProcessReport {
    use Future::AsyncAwait;
    use IO::Handle;
    use POSIX ();

    sub new ($class, $name) { bless { name => $name }, $class }

    sub produce ($self, $writer) {
        my $command = $commands{$self->{name}};
        pipe(my $read, my $write) or die "pipe: $!";
        defined $read->blocking(0) or die "nonblocking read: $!";
        my $pid = fork() // die "fork: $!";
        if (!$pid) {
            close $read;
            open STDOUT, '>&', $write or POSIX::_exit(126);
            close $write;
            exec { $command->[0] } @$command or POSIX::_exit(127);
        }
        close $write;
        $self->{pid} = $pid;
        $self->{stdout} = $read;
        $self->{registration} = $writer->connection->on_end(sub { $self->stop });
        return $writer->pipe_from($self);
    }

    # This producer owns the child. TERM closes its stdout and wakes sysread.
    # Both demo commands honor TERM. Other programs may need a deadline.
    sub stop ($self) {
        return if $self->{eof} || $self->{stopping};
        $self->{stopping} = 1;
        kill 'TERM', $self->{pid};
    }

    async sub next_chunk ($self) {
        my $bytes = await Future::IO->sysread($self->{stdout}, 4096);
        return $bytes if length $bytes;
        $self->{eof} = 1;
        return undef;
    }

    async sub close ($self, $outcome) {
        return unless my $pid = $self->{pid};
        $self->{registration}->remove;
        $self->stop;
        my $status = await Future::IO->waitpid($pid);
        my $stdout = delete $self->{stdout};
        close $stdout or die "close report pipe: $!";
        warn "$self->{name} pid $pid reaped: $outcome, status $status\n";
    }
}

sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my ($name) = $scope->{path} =~ m{\A/reports/([^/]+)\z};
    my $response = defined $name && exists $commands{$name}
        ? PAGI::Response::Stream->new(
            content_type => 'text/plain', body => ProcessReport->new($name),
        )
        : PAGI::Response::Text->new(status => 404, content => "Unknown report\n");
    return $response->call($scope, $receive, $send);
};

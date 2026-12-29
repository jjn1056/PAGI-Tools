package PAGI::App::Healthcheck;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Class::Tiny qw(version), { checks => sub { {} } };
use Future ();
use Future::AsyncAwait;
use PAGI::Response::JSON ();

my $started = time;

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    die "Healthcheck requires an http scope\n" unless $scope->{type} eq 'http';

    my $checks = $self->checks;
    my %results;
    my $healthy = 1;
    my $first_error;
    for my $name (sort keys %$checks) {
        my $passed;
        my $completed = eval {
            $passed = await Future->wrap(scalar $checks->{$name}->());
            1;
        };
        $first_error //= $@ unless $completed;
        $results{$name} = { status => $passed ? 'ok' : 'error' };
        $healthy = 0 unless $passed;
    }

    my $now = time;
    my $report = {
        status => $healthy ? 'ok' : 'error',
        timestamp => $now,
        uptime => $now - $started,
    };
    $report->{checks} = \%results if %results;
    $report->{version} = $self->version if defined $self->version;
    await PAGI::Response::JSON->new(
        status => $healthy ? 200 : 503,
        headers => [['cache-control', 'no-cache']],
        content => $report,
    )->call($scope, $receive, $send);

    die $first_error if defined $first_error;
    return;
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::App::Healthcheck - Report an application's health as JSON

=head1 SYNOPSIS

    use v5.40;
    use PAGI::App::Healthcheck;

    my $health = PAGI::App::Healthcheck->new;   # a plain liveness endpoint

    sub readiness_endpoint ($pool) {
        return PAGI::App::Healthcheck->new(
            version => '1.2',
            checks  => { database => sub { $pool->ping } },
        );
    }

=head1 DESCRIPTION

Mount this HTTP application at the path your monitoring system probes.
With no checks it answers 200. Give it named checks to report whether
the application is ready to handle work.

Each check takes no arguments and returns a true or false value, or a
Future yielding one. The app runs the checks in name order and waits
for each before starting the next. A false value, an exception or a
failed Future makes the response a 503. Subsequent checks still run.
The report contains no exception messages.

A false return simply marks a check as unhealthy. If a check throws or
its Future fails, Healthcheck rethrows the first exception in check
order after sending the complete report so the server can log it.
Later failures still appear in the report by name and status.

The report includes C<status> (C<ok> or C<error>), a Unix C<timestamp>
and C<uptime> in seconds since the module was loaded. C<version> appears
when supplied. When you supply checks, C<checks> maps each name to its
own C<status>.

=head1 SEE ALSO

L<PAGI::App>, L<PAGI::Response::JSON>

=cut

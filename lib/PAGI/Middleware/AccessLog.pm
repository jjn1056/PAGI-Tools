package PAGI::Middleware::AccessLog;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Class::Tiny { format => 'combined', logger => sub { return sub { warn @_ } } };
use Future::AsyncAwait;
use POSIX ();
use Time::HiRes ();
use PAGI::HTTPConnection ();

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    return await $self->app->($scope, $receive, $send) unless $scope->{type} eq 'http';

    my $started = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC());
    my $conn = PAGI::HTTPConnection->new(scope => $scope);
    my $method = $scope->{method} // '-';
    my $version = $conn->http_version;
    my $peer = $conn->client;
    my $ip = $peer ? $peer->[0] // '-' : '-';
    my $status;
    my $size = 0;
    my $observe = sub {
        my ($event) = @_;
        if ($event->{type} eq 'http.response.start') {
            $status = $event->{status};
        } elsif ($event->{type} eq 'http.response.body') {
            $size += length($event->{body} // '');
        }
        return $send->($event);
    };

    my $ok = eval { await $self->app->($scope, $receive, $observe); 1 };
    my $error = $@;
    my $connection = $conn->connection;
    my $reason = defined $connection ? $connection->disconnect_reason : undef;
    $status //= $ok || defined $reason ? 0 : 500;
    my $elapsed = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) - $started;
    my $target = $conn->request_uri;
    my $format = $self->format;
    my $line;
    if ($format eq 'combined' || $format eq 'common') {
        my $stamp = POSIX::strftime('%d/%b/%Y:%H:%M:%S %z', localtime);
        $line = qq{$ip - - [$stamp] "$method $target HTTP/$version" $status $size};
        if ($format eq 'combined') {
            $line .= ' ' . _quoted_header($conn->headers, $_) for qw(referer user-agent);
            $line .= sprintf(' %.3fs', $elapsed);
        }
    } else {
        $line = sprintf('%s %s %d %.3fs', $method, $target, $status, $elapsed);
    }

    $line .= " aborted=$reason" if defined $reason && length $reason;
    if (!$ok) {
        eval { $self->logger->("$line\n"); 1 } or warn $@;
        die $error;
    }
    $self->logger->("$line\n");
    return;
}

sub _quoted_header {
    my ($headers, $name) = @_;
    my $values = $headers->get_all($name);
    my $value = @$values ? join(', ', @$values) : '-';
    $value =~ s/(["\\])/\\$1/g;
    $value =~ s/([\x00-\x1F\x7F])/sprintf('\\x%02X', ord $1)/ge;
    return qq{"$value"};
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::AccessLog - Log each HTTP request when the application returns

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::AccessLog;

    my $logged = PAGI::Middleware::AccessLog->new(
        format => 'tiny',
        logger => sub ($line) { print STDERR $line },
    )->wrap($app);

=head1 DESCRIPTION

Writes one newline-terminated record when the HTTP application finishes or
raises an exception. Other scope types pass through. The request target
is L<PAGI::HTTPConnection/request_uri> as received on entry, including
the mount prefix and query. A downstream rewrite leaves that target intact.

The size is the sum of inline body bytes the application sent through the
middleware. A delegated file or filehandle adds zero. The transport may
still have bytes queued when the application returns. If the connection
reports a disconnect reason, the line ends with C<aborted=> and that reason.
The status and bytes are the events seen here. An outer layer may change
a status or fail to send a chunk. The server records what it accepted.
Neither log can confirm receipt by the client.

An interruption before a start uses status C<0>, the same as a return
without a start. Other failures before a start use C<500>. The original
exception propagates to the caller, including all Future failure details.

=head1 CONSTRUCTOR ARGUMENTS

=head2 logger

A callback that receives the completed line, including its newline.
The default calls C<warn>.

=head2 format

C<combined> is the default. It includes the client IP, local timestamp,
request, status, inline byte count, Referer, User-Agent and elapsed seconds.
Repeated Referer or User-Agent fields are joined in received order.
Quotes and backslashes in these fields get a backslash prefix. ASCII
control bytes are written as C<\xHH>.

    127.0.0.1 - - [06/Dec/2026:10:00:00 +0000] "GET /orders HTTP/1.1" 200 42 "-" "curl" 0.003s

C<common> ends after the byte count. C<tiny> gives the method, request
target, status and elapsed seconds:

    GET /orders 200 0.003s

=cut

#!/usr/bin/env perl
# Responses written as they're made, with PAGI::Response::Stream:
#
#   /count      a line a second, then the end
#   /download   this file, relayed from a source, then its SHA-256 and
#               length as trailers
#   /events     NDJSON, one JSON object a line, with PAGI::Response::NDJSON
#   /feed       messages as they're published, until the client leaves
#   /manual     the same subscription, with the read loop written out
#   /batch      three concurrent writes, joined before returning
#   /combined   two reports, each released by their common producer
#   /feed-10s   follow the feed with a ten-second connection deadline
#   /publish    sends the message parameter to everyone following the feed
#
#   pagi-server --workers 1 --app examples/response/stream.pl --port 5000
#   curl -N http://localhost:5000/count
#   curl --raw -i http://localhost:5000/download   # --raw shows the trailers
#   curl -N http://localhost:5000/events
#   curl -N http://localhost:5000/feed             # waits; leave with Ctrl-C
#   curl -G --data-urlencode 'message=Grüße 🌍' http://localhost:5000/publish
#   curl -N http://localhost:5000/feed-10s
#
# How each feed subscription ended is logged to the server's STDERR. Text goes out as
# UTF-8: write_text for characters, write for bytes you already have.

use v5.40;
use utf8;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Digest::SHA ();
use PAGI::Utils qw(abort_after elapsed);
use Encode ();
use PAGI::HTTPConnection;
use PAGI::Response::Text;
use PAGI::Response::Stream;
use PAGI::Response::NDJSON;

# The source reads bytes. The /download handler decides what to do with them.
package FileSource {
    use Future::AsyncAwait;

    sub new ($class, $path) {
        open my $fh, '<:raw', $path or die "can't read $path: $!\n";
        return bless { fh => $fh }, $class;
    }

    async sub next_chunk ($self) {
        my $read = sysread $self->{fh}, my $chunk, 4096;
        die "can't read: $!\n" unless defined $read;
        return $read ? $chunk : undef;
    }
}

# One feed per worker. /publish reaches only this worker's subscribers.
# Each client has its own subscription, so leaving ends only its own wait.
package Feed {
    use Scalar::Util ();

    sub new ($class) { return bless { subscriptions => {} }, $class }

    sub subscribe ($self) {
        my $subscription = Feed::Subscription->new($self);
        $self->{subscriptions}{ Scalar::Util::refaddr($subscription) } = $subscription;
        return $subscription;
    }

    sub unsubscribe ($self, $subscription) {
        delete $self->{subscriptions}{ Scalar::Util::refaddr($subscription) };
    }

    sub publish ($self, $message) {
        $_->deliver($message) for values %{ $self->{subscriptions} };
        return scalar keys %{ $self->{subscriptions} };
    }
}

package Feed::Subscription {
    use Future::AsyncAwait;

    sub new ($class, $feed) {
        # Send the greeting first, including when a message arrives during that write.
        return bless { feed => $feed, queue => ['Following the feed. Publish with /publish?message=hello'] }, $class;
    }

    async sub next_chunk ($self) {
        my $message = @{ $self->{queue} }
            ? shift @{ $self->{queue} }
            : await ($self->{waiting} = Future->new);
        return undef unless defined $message;
        return Encode::encode('UTF-8', "$message\n", Encode::FB_CROAK);
    }

    async sub close ($self, $outcome) {
        $self->{feed}->unsubscribe($self);
        warn "feed ended: $outcome\n";
    }

    # Clear state first. Completing the wait can resume close immediately.
    sub stop ($self) {
        $self->{stopped} = 1;
        my $waiting = delete $self->{waiting} or return;
        $waiting->done(undef);
    }

    sub deliver ($self, $message) {
        return if $self->{stopped};
        my $waiting = delete $self->{waiting};
        return $waiting->done($message) if $waiting && !$waiting->is_ready;
        push @{ $self->{queue} }, $message;
    }
}

my $feed = Feed->new;

# The producer owns one subscription, including during the greeting.
package Feed::Producer {
    use Future::AsyncAwait;

    sub new ($class, $feed, $manual) { bless { feed => $feed, manual => $manual }, $class }

    sub produce ($self, $writer) {
        my $source = $self->{subscription} = $self->{feed}->subscribe;
        $self->{registration} = $writer->connection->on_end(sub { $source->stop });
        return $self->manual($writer, $source) if $self->{manual};
        return $writer->pipe_from($source);
    }

    # /manual spells out what /feed asks pipe_from to do.
    async sub manual ($self, $writer, $source) {
        while ($writer->is_connected) {
            my $bytes = await $source->next_chunk;
            last unless $writer->is_connected && defined $bytes;
            await $writer->write($bytes) if length $bytes;
        }
    }

    async sub close ($self, $outcome) {
        return unless my $subscription = delete $self->{subscription};
        $self->{registration}->remove;
        await $subscription->close($outcome);
    }
}

sub follow_feed ($manual = 0) {
    return PAGI::Response::Stream->new(
        content_type => 'text/plain; charset=utf-8',
        body         => Feed::Producer->new($feed, $manual),
    );
}

# Two small in-memory files stand in for separate report exports.
package ReportPart {
    use Future::AsyncAwait;

    sub open ($class, $name) {
        my $data = "$name\n";
        open my $fh, '<', \$data or die "$name: $!";
        return bless { name => $name, fh => $fh }, $class;
    }

    async sub next_chunk ($self) {
        return scalar readline $self->{fh};
    }

    async sub close ($self, $outcome) {
        close $self->{fh} or die "$self->{name}: $!";
        warn "$self->{name} ended: $outcome\n";
    }
}

package CombinedReport {
    use Future::AsyncAwait;

    sub new ($class) { bless { parts => [] }, $class }

    async sub produce ($self, $writer) {
        # Record each acquisition before opening the next part.
        for my $name (qw(first second)) {
            push @{$self->{parts}}, ReportPart->open($name);
        }
        for my $part (@{$self->{parts}}) {
            last unless $writer->is_connected;
            await $writer->pipe_from($part);
        }
    }

    async sub close ($self, $outcome) {
        for my $part (@{$self->{parts}}) {
            eval { await $part->close($outcome); 1 } or warn $@;
        }
    }
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $path = $scope->{path};

    if ($path eq '/feed-10s') {
        # Abort wakes an idle reader. The producer still awaits any pending send.
        return await abort_after($scope->{'pagi.connection'}, 10, sub {
            follow_feed()->call($scope, $receive, $send);
        });
    }

    my $response;
    if ($path eq '/count') {
        $response = PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            body         => async sub ($writer) {
                my $end = $writer->connection->end_future;
                for my $n (1 .. 3) {
                    await $writer->write_text("Line $n of 3 ✔\n");
                    last unless await elapsed(sub { Future::IO->sleep(1) }, until => $end);
                }
            },    # returning ends the stream
        );
    }
    elsif ($path eq '/download') {
        $response = PAGI::Response::Stream->new(
            content_type => 'text/plain; charset=utf-8',
            has_trailers => 1,
            body         => async sub ($writer) {
                my $file = FileSource->new(__FILE__);    # the request's own source
                my ($sha, $length) = (Digest::SHA->new(256), 0);
                await $writer->pipe_from($file, via => sub ($bytes) {
                    $sha->add($bytes);
                    $length += length $bytes;
                    return $writer->write($bytes);
                });
                return unless $writer->is_connected;
                # Content-Length cannot be a trailer, so use our own field.
                $writer->set_trailers([
                    ['content-digest', 'sha-256=:' . $sha->b64digest . '=:'],
                    ['x-body-length',  $length],
                ]);
            },
        );
    }
    elsif ($path eq '/events') {
        # Each item is one line of JSON: write_item encodes it.
        $response = PAGI::Response::NDJSON->new(body => async sub ($writer) {
            my $id = 0;
            my $end = $writer->connection->end_future;
            for my $city ('Zürich', 'Kraków', 'São Paulo') {    # characters; NDJSON encodes
                await $writer->write_item({ id => ++$id, city => $city });
                last unless await elapsed(sub { Future::IO->sleep(0.5) }, until => $end);
            }
        });
    }
    elsif ($path eq '/feed' || $path eq '/manual') {
        $response = follow_feed($path eq '/manual');
    }
    elsif ($path eq '/batch') {
        $response = PAGI::Response::Stream->new(
            content_type => 'text/plain',
            body => async sub ($writer) {
                my @writes = map { $writer->write("$_\n") } qw(one two three);
                await Future->wait_all(@writes);
                # A later audit failure takes precedence over an interrupted write.
                my $reason = $writer->connection->disconnect_reason;
                my ($interrupted, $error);
                for my $write (@writes) {
                    next if $write->is_done;
                    my (undef, $category, $cause) = $write->is_failed ? $write->failure : ();
                    if (($category // '') eq 'pagi.disconnected' && defined $reason
                            && defined $cause && $cause eq $reason) {
                        $interrupted //= $write;
                    } else {
                        $error //= $write;
                    }
                }
                $error->get if $error;
                $interrupted->get if $interrupted;
            },
        );
    }
    elsif ($path eq '/combined') {
        $response = PAGI::Response::Stream->new(
            content_type => 'text/plain', body => CombinedReport->new,
        );
    }
    elsif ($path eq '/publish') {
        my $conn = PAGI::HTTPConnection->new(scope => $scope);
        my $message = $conn->query_param('message') // '';
        my $count = $feed->publish($message);
        $response = PAGI::Response::Text->new(content => "Published “$message” to $count follower(s)\n");
    }
    else {
        $response = PAGI::Response::Text->new(status => 404, content => "Not Found\n");
    }

    await $response->call($scope, $receive, $send);
};

$app;

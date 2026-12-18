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
#   /feed-10s   the same, given up after ten seconds
#   /publish    sends the query string, as text, to everyone following the feed
#
#   pagi-server --app examples/response/stream.pl --port 5000
#   curl -N http://localhost:5000/count
#   curl --raw -i http://localhost:5000/download   # --raw shows the trailers
#   curl -N http://localhost:5000/events
#   curl -N http://localhost:5000/feed             # waits; leave with Ctrl-C
#   curl 'http://localhost:5000/publish?Gr%C3%BC%C3%9Fe%20%F0%9F%8C%8D'   # from another terminal: Grüße 🌍
#   curl -N http://localhost:5000/feed-10s
#
# How each feed subscription ended is logged to the server's STDERR. Text goes out as
# UTF-8: write_text for characters, write for bytes you already have.

use v5.40;
use utf8;
use Future;
use Future::AsyncAwait;
use Future::IO;
use PAGI::Utils qw(elapsed);
use Encode ();
use PAGI::Response::Text;
use PAGI::Response::Stream;
use PAGI::Response::NDJSON;

# A file read a chunk at a time, keeping a SHA-256 and a count of what it
# has given: pipe_from relays it, and its trailers say what was sent.
package FileSource {
    use Future::AsyncAwait;
    use Digest::SHA ();

    sub new ($class, $path) {
        open my $fh, '<:raw', $path or die "can't read $path: $!\n";
        return bless { fh => $fh, sha => Digest::SHA->new(256), length => 0 }, $class;
    }

    async sub next_chunk ($self) {
        my $read = sysread $self->{fh}, my $chunk, 4096;
        die "can't read: $!\n" unless defined $read;
        return undef unless $read;    # the end of the file
        $self->{sha}->add($chunk);
        $self->{length} += $read;
        return $chunk;
    }

    # Content-Digest (RFC 9530) is made to be sent as a trailer. The length
    # goes in a field of our own: Content-Length can't be a trailer.
    sub trailers ($self) {
        return [
            ['content-digest', 'sha-256=:' . $self->{sha}->b64digest . '=:'],
            ['x-body-length',  $self->{length}],
        ];
    }
}

# One feed for the whole application. Each client that follows it gets a
# subscription of its own, so a client leaving cancels only its own wait.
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
        return bless { feed => $feed, queue => ['Following the feed; publish with /publish?your-message'] }, $class;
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

# The query string is bytes, percent-escaped: unescape it, then decode the
# UTF-8 to characters (a malformed byte becomes U+FFFD).
sub message_from ($query) {
    $query =~ tr/+/ /;
    $query =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
    return Encode::decode('UTF-8', $query);
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
    my $path = $scope->{path};

    if ($path eq '/feed-10s') {
        # Abort wakes an idle read. A pending send still belongs to the producer.
        my $timer = Future::IO->sleep(10)->on_done(sub {
            $scope->{'pagi.connection'}->abort('ten seconds are up');
        });
        my $ok = eval { await follow_feed()->call($scope, $receive, $send); 1 };
        my $error = $@;
        $timer->cancel unless $timer->is_ready;
        die $error unless $ok;
        return;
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
                await $writer->pipe_from($file);
                $writer->set_trailers($file->trailers) if $writer->is_connected;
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
        my $message = message_from($scope->{query_string} // '');
        my $count = $feed->publish($message);
        $response = PAGI::Response::Text->new(content => "Published “$message” to $count follower(s)\n");
    }
    else {
        $response = PAGI::Response::Text->new(status => 404, content => "Not Found\n");
    }

    await $response->call($scope, $receive, $send);
};

$app;

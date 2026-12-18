#!/usr/bin/env perl
# Each follower owns one feed subscription. The producer releases it when
# the stream ends, including a disconnect before the first write.
#
#   /feed       messages as they're published, until the client leaves
#   /feed-10s   the same, given up after ten seconds
#   /publish    sends the query string, as text, to everyone following the feed
#
# For a byte source see /download in stream.pl. For an NDJSON item cursor
# see /people in ndjson-source.pl.
#
#   pagi-server -I lib --app examples/response/stream-source.pl --port 5000
#   curl -N http://localhost:5000/feed             # waits; leave with Ctrl-C
#   curl 'http://localhost:5000/publish?Gr%C3%BC%C3%9Fe%20%F0%9F%8C%8D'   # from another terminal: Grüße 🌍
#   curl -N http://localhost:5000/feed-10s
#
# Each close logs the stream outcome to the server's STDERR.

use v5.40;
use utf8;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Encode ();
use PAGI::Response::Text;
use PAGI::Response::Stream;

# One feed for the whole application. Each client that follows it gets a
# subscription of its own, so a client leaving cancels only its own wait.
package Feed {
    use Scalar::Util ();

    sub new ($class) { return bless { subscriptions => {} }, $class }

    sub subscribe ($self) {
        my $subscription = Feed::Subscription->new;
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
    sub new ($class) { return bless { queue => [], waiting => undef }, $class }

    # The next message: at once if one is queued, else a Future of its own.
    sub next ($self) {
        return Future->done(shift @{ $self->{queue} }) if @{ $self->{queue} };
        return $self->{waiting} = Future->new;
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

# This producer already owns a subscription before the request runs.
# close unsubscribes even if the client leaves before the first write.
package Feed::Follower {
    use Future::AsyncAwait;

    sub new ($class, $feed) {
        return bless { feed => $feed, subscription => $feed->subscribe }, $class;
    }

    async sub produce ($self, $writer) {
        my $sub = $self->{subscription};
        $self->{registration} = $writer->connection->on_end(sub { $sub->stop });
        await $writer->write("Following the feed; publish with /publish?your-message\n");
        while ($writer->is_connected) {
            my $message = await $sub->next;
            last unless $writer->is_connected && defined $message;
            await $writer->write_text("$message\n");
        }
    }

    async sub close ($self, $outcome) {
        $self->{registration}->remove if $self->{registration};
        $self->{feed}->unsubscribe($self->{subscription});
        warn "feed ended: $outcome\n";
    }
}

my $feed = Feed->new;

sub follow_feed () {
    return PAGI::Response::Stream->new(
        content_type => 'text/plain; charset=utf-8',
        body         => Feed::Follower->new($feed),
    );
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
        # To give up on a stream, end the connection: the source's wait is
        # woken and it is closed, as when the client leaves.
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
    if ($path eq '/feed') {
        $response = follow_feed();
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

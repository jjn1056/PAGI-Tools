#!/usr/bin/env perl
# Each follower owns one feed subscription. The producer releases it when
# the stream ends, including a disconnect before the first write.
#
#   /feed       messages as they're published, until the client leaves
#   /feed-10s   the same, given up after ten seconds
#   /publish    sends the message parameter to everyone following the feed
#
# For a byte source see /download in stream.pl. For an NDJSON item cursor
# see /people in ndjson-source.pl.
#
#   pagi-server -I lib --workers 1 --app examples/response/stream-source.pl --port 5000
#   curl -N http://localhost:5000/feed             # waits; leave with Ctrl-C
#   curl -G --data-urlencode 'message=Grüße 🌍' http://localhost:5000/publish
#   curl -N http://localhost:5000/feed-10s
#
# Each close logs the stream outcome to the server's STDERR.

use v5.40;
use utf8;
use Future;
use Future::AsyncAwait;
use PAGI::Utils qw(abort_after);
use PAGI::HTTPConnection;
use PAGI::Response::Text;
use PAGI::Response::Stream;

# One feed per worker. /publish reaches only this worker's subscribers.
# Each client has its own subscription, so leaving ends only its own wait.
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
        await $writer->write("Following the feed. Publish with /publish?message=hello\n");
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
    if ($path eq '/feed') {
        $response = follow_feed();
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

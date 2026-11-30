#!/usr/bin/env perl
# stream.pl again, with sources in place of code, for the routes that are a
# producer of chunks: each hands PAGI::Response::Stream an object it asks
# for the next chunk, and the responses are the same. Compare the two files
# side by side.
#
#   /count      a line a second, then the end
#   /events     NDJSON, one JSON object a line, with PAGI::Response::NDJSON
#   /feed       messages as they're published, until the client leaves
#   /feed-10s   the same, given up after ten seconds
#   /publish    sends the query string, as text, to everyone following the feed
#
# stream.pl's /download is not here: it sends trailers, which only code can
# return, and it stays push.
#
#   pagi-server --app examples/response/stream-source.pl --port 5000
#   curl -N http://localhost:5000/count
#   curl -N http://localhost:5000/events
#   curl -N http://localhost:5000/feed             # waits; leave with Ctrl-C
#   curl 'http://localhost:5000/publish?Gr%C3%BC%C3%9Fe%20%F0%9F%8C%8D'   # from another terminal: Grüße 🌍
#   curl -N http://localhost:5000/feed-10s
#
# How each stream ended is logged to the server's STDERR, from the
# source's close. A source
# gives bytes: text is encoded as UTF-8 before it is returned.

use v5.40;
use utf8;
use Future;
use Future::AsyncAwait;
use Future::IO;
use Encode ();
use PAGI::Response::Text;
use PAGI::Response::Stream;
use PAGI::Response::NDJSON;

# Three lines, a second apart: a source of chunks. next_chunk gives the
# next, or undef when there are no more.
package Lines {
    use Future::AsyncAwait;

    sub new ($class, $count) { return bless { count => $count, n => 0 }, $class }

    async sub next_chunk ($self) {
        return undef if $self->{n} == $self->{count};    # the end of the stream
        await Future::IO->sleep(1) if $self->{n};
        my $n = ++$self->{n};
        return Encode::encode('UTF-8', "Line $n of $self->{count} ✔\n");
    }

    sub close ($self, $outcome) { warn "lines ended: $outcome\n" }
}

# Cities, half a second apart: a source of items, for NDJSON to encode.
package Cities {
    use Future::AsyncAwait;

    sub new ($class, @cities) { return bless { cities => [@cities], id => 0 }, $class }

    async sub next_item ($self) {
        my $city = shift @{ $self->{cities} } // return undef;
        await Future::IO->sleep(0.5) if $self->{id};
        return { id => ++$self->{id}, city => $city };    # characters; NDJSON encodes
    }

    sub close ($self, $outcome) { warn "cities ended: $outcome\n" }
}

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

    sub deliver ($self, $message) {
        my $waiting = delete $self->{waiting};
        return $waiting->done($message) if $waiting && !$waiting->is_ready;
        push @{ $self->{queue} }, $message;
    }
}

# Following a feed: a source that never ends by itself. When the client
# leaves, the Future next_chunk returned is cancelled, and close
# unsubscribes.
package Feed::Follower {
    use Future::AsyncAwait;

    sub new ($class, $feed) {
        return bless { feed => $feed, subscription => $feed->subscribe, greeted => 0 }, $class;
    }

    async sub next_chunk ($self) {
        # A first line, so the client has the headers before any message.
        return "Following the feed; publish with /publish?your-message\n" unless $self->{greeted}++;
        my $message = await $self->{subscription}->next;
        return Encode::encode('UTF-8', "$message\n");    # characters, sent as UTF-8
    }

    sub close ($self, $outcome) {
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
        # cancelled and it is closed, as when the client leaves.
        my $timer = Future::IO->sleep(10)->on_done(sub {
            $scope->{'pagi.connection'}->abort('ten seconds are up');
        });
        await follow_feed()->call($scope, $receive, $send);
        $timer->cancel;
        return;
    }

    my $response;
    if ($path eq '/count') {
        $response = PAGI::Response::Stream->new(content_type => 'text/plain; charset=utf-8', body => Lines->new(3));
    }
    elsif ($path eq '/events') {
        $response = PAGI::Response::NDJSON->new(items => Cities->new('Zürich', 'Kraków', 'São Paulo'));
    }
    elsif ($path eq '/feed') {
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

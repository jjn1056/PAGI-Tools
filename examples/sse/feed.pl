#!/usr/bin/env perl
# pagi-server -Ilib --app examples/sse/feed.pl --port 5000
# curl -N -H 'Accept: text/event-stream' http://localhost:5000/piped
# Repeat for /manual and /json.
use v5.40;
use Future::AsyncAwait;
use PAGI::SSE;
use PAGI::Response::Text;

package ReportFeed {
    use Future::AsyncAwait;

    sub subscribe ($class) {
        return bless { items => [
            { id => 7, sequence => 4200, event => 'progress', percent => 50 },
            'ready', 0, '', "a\nb",
        ] }, $class;
    }

    async sub next_item ($self) { return shift @{$self->{items}} }

    async sub unsubscribe ($self) {
        delete $self->{items};
        warn "report unsubscribed\n";
    }
}

# A report ID belongs to the record. Its sequence is the feed position a
# browser can send back as Last-Event-ID.
async sub manual ($sse, $feed, $json) {
    while ($sse->is_started) {
        my $item = await $sse->connection->cancel_on_end(sub { $feed->next_item });
        last unless $sse->is_started && defined $item;
        if ($json) {
            await $sse->send_json($item);
        } elsif (ref $item eq 'HASH') {
            await $sse->send_event(id => "$item->{sequence}", event => $item->{event}, data => $item);
        } else {
            await $sse->send_event(data => $item);
        }
    }
}

async sub ($scope, $receive, $send) {
    my $sse = PAGI::SSE->new(scope => $scope, receive => $receive, send => $send);
    my $path = $scope->{path};
    return await $sse->decline(PAGI::Response::Text->new(status => 404, content => 'Unknown feed'))
        unless $path =~ m{\A/(piped|manual|json)\z};

    await $sse->start;
    return unless $sse->is_started;
    my $feed = ReportFeed->subscribe;
    my $ok = eval {
        if ($path eq '/piped') {
            await $sse->pipe_from($feed);
        } else {
            await manual($sse, $feed, $path eq '/json');
        }
        await $sse->send_event(event => 'done', data => 'complete') if $sse->is_started;
        await $sse->close if $sse->is_started;
        1;
    };
    my $error = $@;
    await $feed->unsubscribe;
    die $error unless $ok;
};

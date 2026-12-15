#!/usr/bin/env perl
# Compare /people, /sorted and /broken with the callbacks in ndjson.pl.
# Compare /bytes with /array in that app to see which path encodes JSON.
#
#   pagi-server --app examples/response/ndjson-source.pl --port 5000
#   curl -N http://localhost:5000/bytes           # compare /array in ndjson.pl
#   curl -N http://localhost:5000/people          # a record every half second
#   curl -N http://localhost:5000/sorted          # the same, keys in order
#   curl -N http://localhost:5000/broken          # a record JSON can't carry ends it
#
# How each stream ended is logged to the server's STDERR, from the
# source's close.

use v5.40;
use utf8;
use Future::AsyncAwait;
use Future::IO;
use PAGI::Response::NDJSON;

# People, one at a time, as a database cursor would give them: a source of
# items. next_item gives the next, or undef when there are no more; close
# is called once the stream has ended, and told how.
package People {
    use Future::AsyncAwait;

    sub new ($class) {
        return bless { rows => [
            { id => 1, name => 'Zoë',    city => 'Zürich' },
            { id => 2, name => 'Łukasz', city => 'Kraków' },
            { id => 3, name => 'João',   city => 'São Paulo' },
        ] }, $class;
    }

    async sub next_item ($self) {
        my $person = shift @{ $self->{rows} };    # undef at the end
        # A finite cursor read may finish after disconnect. The adapter
        # discards the row and awaits close without pulling another row.
        await Future::IO->sleep(0.5);
        return $person;                           # one line of JSON
    }

    async sub close ($self, $outcome) { warn "people ended: $outcome\n" }
}

# A source that reports when the stream ends.
package Each {
    use Future::AsyncAwait;
    sub new ($class, @items) { return bless { items => [@items] }, $class }
    async sub next_item ($self) { return shift @{ $self->{items} } }
    async sub close ($self, $outcome) { warn "items ended: $outcome\n" }
}

# These lines are already JSON bytes. Passing one to write_item would
# encode it a second time as a quoted string.
package SavedLines {
    use Future::AsyncAwait;

    sub new ($class) { bless {}, $class }

    sub produce ($self, $writer) {
        my $bytes = qq({"id":1}\n{"id":2}\n);
        open my $fh, '<', \$bytes or die "open saved lines: $!";
        $self->{fh} = $fh;
        return $writer->pipe_from($self);
    }

    async sub next_chunk ($self) { return scalar readline $self->{fh} }

    async sub close ($self, $outcome) {
        return unless my $fh = delete $self->{fh};
        close $fh or die "close saved lines: $!";
        warn "bytes ended: $outcome\n";
    }
}

# A format of NDJSON's own: its keys sorted, by giving it an encoder.
package Sorted::NDJSON {
    use parent -norequire, 'PAGI::Response::NDJSON';
    use JSON::MaybeXS ();
    sub json_encoder ($self) { return JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1, canonical => 1) }
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';

    my $response =
        $scope->{path} eq '/people' ? PAGI::Response::NDJSON->new(items => People->new)
      : $scope->{path} eq '/bytes' ? PAGI::Response::NDJSON->new(body => SavedLines->new)
      : $scope->{path} eq '/sorted' ? Sorted::NDJSON->new(items => People->new)
      : $scope->{path} eq '/broken' ? PAGI::Response::NDJSON->new(
            items => Each->new({ ok => 1 }, { handler => sub { 1 } }),    # JSON can't carry code: the stream fails
        )
      : PAGI::Response::NDJSON->new(status => 404, items => Each->new({ error => 'not found' }));

    await $response->call($scope, $receive, $send);
};

$app;

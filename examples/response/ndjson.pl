#!/usr/bin/env perl
# Newline-delimited JSON with PAGI::Response::NDJSON: the body writes items,
# and each goes out as one line of JSON, as it's written. A client reads the
# lines as they come, rather than waiting for the whole response.
#
#   pagi-server --app examples/response/ndjson.pl --port 5000
#   curl -N http://localhost:5000/array           # compare /bytes in ndjson-source.pl
#   curl -N http://localhost:5000/people          # a record every half second
#   curl -N http://localhost:5000/sorted          # the same, keys in order
#   curl -N http://localhost:5000/broken          # a record JSON can't carry ends it

use v5.40;
use utf8;
use Future::AsyncAwait;
use Future::IO;
use PAGI::Response::NDJSON;

# A per-request producer logs the outcome once the final send has settled.
package PeopleExport {
    use Future::AsyncAwait;
    use PAGI::Utils qw(elapsed);

    sub new ($class, %args) { return bless \%args, $class }

    async sub produce ($self, $writer) {
        my $end = $writer->connection->end_future;
        for my $row (@{ $self->{rows} }) {
            await $writer->write_item($row);
            last if $self->{delay} && !await elapsed(sub { Future::IO->sleep($self->{delay}) }, until => $end);
            last unless $writer->is_connected;
        }
    }

    async sub close ($self, $outcome) { warn "$self->{name} ended: $outcome\n" }
}

# A format of NDJSON's own: its keys sorted, by giving it an encoder.
package Sorted::NDJSON {
    use parent -norequire, 'PAGI::Response::NDJSON';
    use JSON::MaybeXS ();
    sub json_encoder ($self) { return JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1, canonical => 1) }
}

sub people_from ($class) {
    return $class->new(body => PeopleExport->new(
        name => 'people', delay => 0.5, rows => [
            { id => 1, name => 'Zoë',    city => 'Zürich' },
            { id => 2, name => 'Łukasz', city => 'Kraków' },
            { id => 3, name => 'João',   city => 'São Paulo' },
        ],
    ));
}

my $app = async sub ($scope, $receive, $send) {
    die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';

    my $response =
        $scope->{path} eq '/people' ? people_from('PAGI::Response::NDJSON')
      : $scope->{path} eq '/array' ? PAGI::Response::NDJSON->new(items => [{id => 1}, {id => 2}])
      : $scope->{path} eq '/sorted' ? people_from('Sorted::NDJSON')
      : $scope->{path} eq '/broken' ? PAGI::Response::NDJSON->new(body => PeopleExport->new(
            name => 'broken', rows => [{ ok => 1 }, { handler => sub { 1 } }],   # JSON can't carry code
        ))
      : PAGI::Response::NDJSON->new(status => 404, body => async sub ($writer) {
            await $writer->write_item({ error => 'not found' });
        });

    await $response->call($scope, $receive, $send);
};

$app;

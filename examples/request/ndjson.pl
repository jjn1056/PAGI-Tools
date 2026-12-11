#!/usr/bin/env perl
#   pagi-server --app examples/request/ndjson.pl --port 5000
#   printf '"yes"\nnull\n"no"\n' | curl --data-binary @- http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use PAGI::Exception::HTTP;
use PAGI::Middleware::ErrorHandler;
use PAGI::Request;
use PAGI::Response::JSON;

package MyApp::NDJSON {
    use JSON::MaybeXS ();

    # Each record ends in LF or CRLF. Blank lines are invalid. The 64 KiB
    # limit counts bytes before LF, including an optional CR.
    async sub each ($class, $reader, $on_record) {
        my $decoder = JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1);
        my $line = '';
        while (defined(my $chunk = await $reader->next_chunk)) {
            my $start = 0;
            while ($start < length $chunk) {
                my $lf = index($chunk, "\n", $start);
                my $end = $lf < 0 ? length($chunk) : $lf;
                my $count = $end - $start;
                PAGI::Exception::HTTP->throw(status_code => 413,
                    client_message => 'NDJSON record exceeds 64 KiB.')
                    if length($line) + $count > 65_536;
                $line .= substr($chunk, $start, $count);
                last if $lf < 0;
                $line =~ s/\r\z//;
                PAGI::Exception::HTTP->throw(status_code => 400,
                    client_message => 'Unexpected CR inside an NDJSON record.') if index($line, "\r") >= 0;
                my $record = eval { $decoder->decode($line) };
                PAGI::Exception::HTTP->throw(status_code => 400,
                    client_message => 'Invalid NDJSON record.', cause => $@) if $@;
                await $on_record->($record);
                $line = '';
                $start = $lf + 1;
            }
        }
        PAGI::Exception::HTTP->throw(status_code => 400,
            client_message => 'The final NDJSON record needs a newline.') if length $line;
        return;
    }
}

# Totals live in this worker. Add a batch only after its final record succeeds.
my %totals = (yes => 0, no => 0, abstain => 0);
my $app = async sub ($scope, $receive, $send) {
    my $request = PAGI::Request->new(scope => $scope, receive => $receive);
    PAGI::Exception::HTTP->throw(status_code => 405, headers => [['allow', 'POST']])
        unless $request->method eq 'POST';
    my %batch;
    await MyApp::NDJSON->each($request->body_stream, async sub ($vote) {
        PAGI::Exception::HTTP->throw(status_code => 400,
            client_message => 'Each vote must be "yes", "no", or null.')
            if defined($vote) && (ref($vote) || ($vote ne 'yes' && $vote ne 'no'));
        ++$batch{$vote // 'abstain'};
    });
    $totals{$_} += $batch{$_} for keys %batch;
    await PAGI::Response::JSON->new(content => \%totals)->call($scope, $receive, $send);
};

PAGI::Middleware::ErrorHandler->new->wrap($app);

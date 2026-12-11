package PAGITest::TempfileRequest;

use v5.24;
use warnings;
use parent 'PAGI::Request';
use File::Temp ();
use Future::AsyncAwait;

async sub store_body {
    my ($self, $reader, $part) = @_;
    my $fh = File::Temp->new(@{ $self->{temp_options} // [] });
    binmode($fh, ':raw') or die "binmode upload: $!";
    while (defined(my $chunk = await $reader->next_chunk)) {
        local $\;
        print {$fh} $chunk or die "write upload: $!";
    }
    seek($fh, 0, 0) or die "rewind upload: $!";
    return $fh;
}

1;

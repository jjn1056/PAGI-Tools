package PAGITest::SSE;
use strict;
use warnings;
use Exporter 'import';
use PAGI::Test::ConnectionState;
use PAGI::SSE;

our @EXPORT_OK = qw(sse_scope);
sub sse_scope {
    return { type => 'sse', method => 'GET', headers => [],
        'pagi.connection' => PAGI::Test::ConnectionState->new, @_ };
}

1;

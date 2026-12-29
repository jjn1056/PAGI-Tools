package PAGI::Exception::_Diagnostic;

use v5.24;
use warnings;

# The argument may be $@ itself. Copy it before localizing $@.
sub text {
    my ($error) = @_;
    local $@;
    return eval { "$error" }
        // '[unprintable ' . ref($error) . ']';
}

1;

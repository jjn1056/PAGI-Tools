package PAGITest::BrokenException;

use v5.24;
use warnings;

package Local::DatabaseError {
    use overload
        bool => sub { 1 },
        '""' => sub {
            my ($self) = @_;
            ++$self->{calls};
            die $self->{inner} if defined $self->{inner};
            die "formatter died\n";
        },
        fallback => 1;

    sub new {
        my ($class, $inner) = @_;
        return bless { calls => 0, inner => $inner }, $class;
    }
}

1;

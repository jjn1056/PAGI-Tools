package PAGI::App::URLMap;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Future ();
use Future::AsyncAwait;
use PAGI::Response::Text ();
use PAGI::Utils ();

my $not_found = PAGI::Response::Text->new(status => 404, content => 'Not Found')->to_app;

sub BUILD {
    my ($self, $args) = @_;
    $self->{mounts} = [];
    $self->{default} = PAGI::Utils::to_app($args->{default}) if defined $args->{default};
    return;
}

sub mount {
    my ($self, $prefix, $app) = @_;
    $prefix =~ s{/+\z}{};
    $prefix = "/$prefix" if length($prefix) && substr($prefix, 0, 1) ne '/';
    push @{ $self->{mounts} }, [$prefix, PAGI::Utils::to_app($app)];
    return $self;
}

sub map {
    my ($self, $mapping) = @_;
    $self->mount($_, $mapping->{$_}) for keys %$mapping;
    return $self;
}

sub to_app {
    my ($self) = @_;
    my @mounts = sort { length($b->[0]) <=> length($a->[0]) } @{ $self->{mounts} };
    my $default = $self->{default};
    return async sub {
        my ($scope, $receive, $send) = @_;
        my $path = $scope->{path} // '/';
        for my $mount (@mounts) {
            my ($prefix, $app) = @$mount;
            next unless $prefix eq '' || $path eq $prefix || index($path, "$prefix/") == 0;
            my $rest = substr($path, length $prefix);
            my $root = $scope->{root_path} // '';
            $root =~ s{/+\z}{} if length $prefix;
            my $child = { %$scope, path => length($rest) ? $rest : '/', root_path => $root . $prefix };
            await Future->wrap($app->($child, $receive, $send));
            return;
        }
        if (defined $default) {
            await Future->wrap($default->($scope, $receive, $send));
            return;
        }
        my $type = $scope->{type} // '<missing>';
        Carp::croak("URLMap has no default for scope type '$type'") unless $type eq 'http';
        await $not_found->($scope, $receive, $send);
        return;
    };
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::App::URLMap - Mount applications at path prefixes

=head1 SYNOPSIS

    use v5.40;
    use PAGI::App::URLMap;
    use PAGI::App::Healthcheck;

    my $map = PAGI::App::URLMap->new;
    $map->mount('/health' => PAGI::App::Healthcheck->new);
    my $app = $map->to_app;

=head1 METHODS

=head2 new(default => $app)

The optional default application receives the original scope when no mount
matches. Without a default, an HTTP miss gets a plain-text 404. For any
other scope type a miss raises an error before sending any events.

=head2 mount($prefix, $app)

Accepts an application code reference or an object with C<to_app>.
Returns the map so mounts can be chained. C<api>, C</api> and C</api/>
register the same prefix. C</> matches every path.

The longest prefix matching whole path segments wins. An app mounted at
C</api> sees C</orders> for C</api/orders> and C</> for C</api>.
Its shallow copy of the scope has the prefix appended to C<root_path>.
C<raw_path>, query bytes, routing metadata, and the connection handle pass
through. An outer middleware still sees the path it received.

=head2 map(\%mapping)

Mounts each prefix and application in the hash and returns the map.

=head2 to_app

Returns an application code reference for the mounts registered so far.
Call it again after adding a mount to serve the new mapping.

=cut

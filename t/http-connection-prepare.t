use v5.24;
use warnings;
use Test2::V0;
use PAGI::HTTPConnection;

package Local::Connection {
    use parent 'PAGI::HTTPConnection';
    use Class::Tiny qw(calls);

    sub prepare {
        my ($self, $args) = @_;
        push @{ $self->calls }, 'prepare', $self->scope;
        $self->SUPER::prepare($args);
    }

    sub prepare_raw_path {
        my ($self, $path, $root, $raw) = @_;
        push @{ $self->calls }, 'raw_path';
        return $self->SUPER::prepare_raw_path($path, $root, $raw) . '/custom';
    }

    sub prepare_headers {
        my ($self, $pairs) = @_;
        push @{ $self->calls }, 'headers';
        return $self->SUPER::prepare_headers([@$pairs, ['cookie', 'extra=yes']]);
    }

    sub prepare_cookies {
        my ($self, $headers) = @_;
        push @{ $self->calls }, 'cookies';
        my $cookies = $self->SUPER::prepare_cookies($headers);
        $cookies->{colour} = delete $cookies->{color};
        return $cookies;
    }

    sub prepare_query_params {
        my ($self, $query, %opts) = @_;
        push @{ $self->calls }, "query $opts{raw}/$opts{strict}";
        return $self->SUPER::prepare_query_params("$query&extra=1", %opts);
    }
}

my @calls;
my $scope = { type => 'http', path => '/items', headers => [['Cookie', 'color=blue']], query_string => 'x=%FF' };
my $conn = Local::Connection->new(scope => $scope, calls => \@calls);
my @built = ('prepare', $scope, qw(raw_path headers cookies), 'query 0/0');
is \@calls, \@built, 'scope and subclass attributes are available before SUPER::prepare';
is $conn->raw_path, '/items/custom', 'raw-path reader uses the subclass result';
is $conn->request_uri, '/items/custom?x=%FF', 'URI uses the same prepared raw path';
$scope->{query_string} = 'x=ok';
is $conn->query_string, 'x=%FF', 'query bytes captured at construction';
is $conn->scope, exact_ref($scope), 'subclass keeps the inherited scope';
is $conn->cookie('colour'), 'blue', 'scalar reader uses the cookie override';
is $conn->cookie('extra'), 'yes', 'cookies use the prepared headers';
is $conn->headers->get_all('cookie'), ['color=blue', 'extra=yes'], 'header reader is cached';
is \@calls, \@built, 'ordinary reads reuse prepared values';

is $conn->query_param('extra'), '1', 'single reader uses the prepared collection';
is $conn->query_param('x'), "\x{fffd}", 'default decoding';
is $conn->query_param('x', raw => 1, strict => 1), "\xFF", 'raw mode';
is $conn->query_param('x', raw => 1), "\xFF", 'same raw cache';
like dies { $conn->query_params(strict => 1) }, qr/UTF-8|malformed/i, 'strict failure reaches caller';
like dies { $conn->query_params(strict => 1) }, qr/UTF-8|malformed/i, 'retry uses the same bytes';
is \@calls, [@built, 'query 1/0', 'query 0/1', 'query 0/1'],
    'only successful calls are cached by effective mode';

subtest 'example reads a legacy cookie through the subclass' => sub {
    skip_all 'example uses Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/app/connection-subclass.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    is $client->get('/', headers => { cookie => 'colour=blue' })->content, "blue\n", 'old name';
    is $client->get('/', headers => { cookie => 'color=red; colour=blue' })->content, "red\n", 'current name wins';
};
done_testing;

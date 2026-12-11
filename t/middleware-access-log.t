use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Middleware::AccessLog;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;

my $bytes = "\x85\xA0\xC3\xA0\xC9";
my $app = async sub {
    my ($scope, undef, $send) = @_;
    $scope->{path} = $scope->{raw_path} = '/rewritten';
    await $send->({ type => 'http.response.start', status => 201, headers => [] });
    await $send->({ type => 'http.response.body', body => $bytes, more => 1 });
    await $send->({ type => 'http.response.body', body => '!' });
};
for my $format (qw(combined common tiny)) {
    my @lines;
    my $mw = PAGI::Middleware::AccessLog->new(
        logger => sub { push @lines, @_ }, ($format eq 'combined' ? () : (format => $format)),
    );
    my $client = PAGI::Test::Client->new(app => $mw->wrap($app), root_path => '/shop');
    my $res = $client->get('/shop/a%2Fb?x=1', headers => [
        ['Referer', 'one'], ['Referer', 'two'], ['User-Agent', ''], ['User-Agent', $bytes],
    ]);
    is $res->content, "$bytes!", "$format forwards every chunk";
    is scalar @lines, 1, "$format writes once";
    if ($format eq 'tiny') {
        like $lines[0], qr{\AGET /shop/a%2Fb\?x=1 201 [0-9]+\.[0-9]{3}s\n\z}, 'tiny';
    } else {
        my $base = qr{\A\S+ - - \[[^\]]+\] "GET /shop/a%2Fb\?x=1 HTTP/1\.1" 201 6};
        like $lines[0], $format eq 'common' ? qr{$base\n\z} : qr{$base "one, two" ", \Q$bytes\E" [0-9.]+s\n\z},
            "$format uses the received URI and inline size";
    }
}

my $scope = { type => 'http', method => 'GET', path => '/report' };
my @events;
my $send = sub { push @events, $_[0]; Future->done };
my @lines;
my $log = PAGI::Middleware::AccessLog->new(format => 'common', logger => sub { push @lines, @_ });
my $exception = bless {}, 'Local::Failure';
{
    my $client = PAGI::Test::Client->new(app => PAGI::Middleware::AccessLog->new(
        app => $app, logger => sub { push @lines, @_ },
    ));
    $client->get('/', headers => [['user-agent', qq{Agent "v1"\\tools}]]);
    like $lines[-1], qr{\Q"Agent \"v1\"\\tools"\E}, 'quoted log field keeps embedded punctuation unambiguous';
}
for my $started (0, 1) {
    @lines = ();
    my $wrapped = $log->wrap(async sub {
        await $_[2]->({ type => 'http.response.start', status => 202 }) if $started;
        die $exception;
    });
    is dies { $wrapped->($scope, undef, $send)->get }, exact_ref($exception), 'original exception';
    my $status = $started ? 202 : 500;
    is scalar @lines, 1, 'one record on error';
    like $lines[0], qr/" $status 0\n\z/, 'status depends on whether start was observed';
}

@lines = ();
my $file = { type => 'http.response.body', file => '/example.txt' };
my $state = PAGI::Test::ConnectionState->new;
my $delegated = $log->wrap(async sub {
    await $_[2]->({ type => 'http.response.start', status => 200 });
    await $_[2]->($file);
    $state->_mark_disconnected('client_closed');
});
$delegated->({ %$scope, 'pagi.connection' => $state }, undef, $send)->get;
is $events[-1], exact_ref($file), 'file delegation passes through intact';
like $lines[0], qr/" 200 0 aborted=client_closed\n\z/, 'inline count and late disconnect reason';

@lines = ();
my $pass = $log->wrap(sub { is $_[2], exact_ref($send), 'unchanged sender'; Future->done });
$pass->({ type => 'websocket' }, undef, $send)->get;
is \@lines, [], 'other protocols bypass logging';

subtest 'custom logger example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    my $app = do './examples/middleware/access-log.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    like warning { is $client->get('/')->status, 200, 'wrapped app responds' },
        qr{\Aaccess: 127\.0\.0\.1 - - \[[^\]]+\] "GET / HTTP/1\.1" 200 3\n\z}, 'common log shows peer and protocol';
};
done_testing;

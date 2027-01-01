use v5.24;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use PAGI::Auth;
use PAGI::Auth::Backend;
use PAGI::Middleware::Authentication;
use PAGI::Request;
use PAGI::Response::Text;
use PAGI::SSE;
use PAGI::WebSocket;
use PAGI::Test::Client;

my (@checks, %lookups, $installed);
sub identify {
    my ($conn) = @_;
    ++$lookups{$conn->scope->{type}};
    my $field = $conn->headers->authorization;
    return PAGI::Auth->anonymous(failure => 'invalid_request') if $field->is_malformed;
    if ($field->is_bearer) {
        push @checks, 'bearer';
        return PAGI::Auth->authenticated(user => 'alice') if $field->token eq '0';
    } elsif ($field->is_basic) {
        push @checks, 'basic';
        return PAGI::Auth->authenticated(user => 'ada')
            if $field->username eq 'ada' && $field->password eq 'test';
    }
    return PAGI::Auth->anonymous;
}

my $backend = PAGI::Auth::Backend->from_code(sub {
    $installed = identify(@_);
    return $installed;
});
my $mw = PAGI::Middleware::Authentication->new(backend => $backend);
my %class = (http => 'PAGI::Request', websocket => 'PAGI::WebSocket', sse => 'PAGI::SSE');
my $app = $mw->wrap(async sub {
    my ($scope, $receive, $send) = @_;
    my $type = $scope->{type};
    my $source = $class{$type}->new(scope => $scope, receive => $receive, send => $send);
    my $auth = PAGI::Auth->from($source);
    is $auth, exact_ref($installed), "$type gets the backend result";
    if ($type eq 'http') {
        my $body = $auth->user // $auth->failure // 'guest';
        await PAGI::Response::Text->new(content => $body)->call(@_);
        return;
    }
    if (!$auth->is_authenticated) {
        my $refusal = PAGI::Response::Text->new(status => 401, content => 'Sign in',
            headers => ['WWW-Authenticate' => 'Bearer realm="demo"']);
        return await $source->deny($refusal) if $type eq 'websocket';
        return await $source->decline($refusal);
    }
    if ($type eq 'websocket') {
        await $source->accept;
    } else {
        await $source->start;
    }
    await $source->send_text('one');
    await $source->send_text('two');
    await $source->close;
});
my $client = PAGI::Test::Client->new(app => $app);

subtest 'mixed backend checks only the selected credential' => sub {
    for my $case (
        [[], 'guest', []],
        [['Digest unknown'], 'guest', []],
        [['Bearer 0'], 'alice', ['bearer']],
        [['Bearer rejected'], 'guest', ['bearer']],
        [['Basic YWRhOnRlc3Q='], 'ada', ['basic']],
        [['Basic YWRhOm5v'], 'guest', ['basic']],
        [['Basic abc'], 'invalid_request', []],
        [['Bearer'], 'invalid_request', []],
        [['Bearer 0', 'Basic YWRhOnRlc3Q='], 'invalid_request', []],
        [['Basic YWRhOnRlc3Q=', 'Bearer 0'], 'invalid_request', []],
        [['Bearer 0', 'Bearer 0'], 'invalid_request', []],
    ) {
        my ($values, $expected, $calls) = @$case;
        @checks = ();
        my $res = $client->get('/', headers => [map { ['Authorization', $_] } @$values]);
        is [$res->text, @checks], [$expected, @$calls];
    }
};

subtest 'the app can refuse before acceptance' => sub {
    for my $res ($client->websocket('/socket')->response, $client->sse('/events')) {
        is [$res->status, $res->header('WWW-Authenticate')], [401, 'Bearer realm="demo"'];
    }
};

subtest 'each stream checks once across multiple events' => sub {
    %lookups = ();
    my $headers = {Authorization => 'Bearer 0'};
    my $ws = $client->websocket('/socket', headers => $headers);
    is [$ws->receive_text, $ws->receive_text], ['one', 'two'];
    $ws->close;
    my $stream = $client->sse('/events', headers => $headers);
    is [map { $stream->receive_event->{data} } 1..2], ['one', 'two'];
    $stream->close;
    is \%lookups, {websocket => 1, sse => 1};
};

done_testing;

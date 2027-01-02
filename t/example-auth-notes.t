use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::HTTPConnection;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/auth-notes/app.pl' or die $@ || $!;
my $client = PAGI::Test::Client->new(app => $app);
sub bearer { return {Authorization => "Bearer $_[0]"} }

my $basic = ['Authorization', 'Basic abc'];
my $editor = ['Authorization', 'Bearer alice-editor'];
my $public = $client->get('/notes')->json;
is $public->{viewer}, 'Guest';
is $client->get('/notes', headers => bearer('alice-editor'))->json->{viewer}, 'Alice';

for my $case (
    [{}, 401],
    [{Authorization => 'Basic abc'}, 401],
    [[$editor, $editor], 400, 'invalid_request'],
    [[$basic, $editor], 400, 'invalid_request'],
    [[$editor, $basic], 400, 'invalid_request'],
    [{Authorization => 'Be@rer token'}, 400, 'invalid_request'],
    [{Authorization => 'Bearer'}, 400, 'invalid_request'],
    [{Authorization => "Bearer\talice-editor"}, 400, 'invalid_request'],
    [bearer('alice editor'), 400, 'invalid_request'],
    [bearer('unknown'), 401, 'invalid_token'],
    [bearer('expired-token'), 401, 'invalid_token'],
) {
    my ($headers, $status, $error) = @$case;
    my $list = $client->get('/notes', headers => $headers);
    is [$list->status, $list->json, $list->header('WWW-Authenticate')],
        [200, $public, undef], 'guest list reveals no rejection details';
    my $expected = 'Bearer realm="notes"';
    $expected .= qq{, error="$error"} if defined $error;
    for my $res ($client->get('/me', headers => $headers),
                 $client->get('/notes/export', headers => $headers),
                 $client->post('/notes', headers => $headers, body => '{')) {
        is [$res->status, $res->header('WWW-Authenticate')], [$status, $expected];
        unlike $res->content, qr/expired|alice-editor|unknown/, 'no private failure or token';
    }
}

for my $case (
    ['alice-reader', 'alice', 'Alice', ['notes:read']],
    ['alice-editor', 'alice', 'Alice', ['notes:read', 'notes:write']],
    ['export-service', 'export-bot', 'Note exporter', ['notes:read']],
) {
    my ($token, $id, $name, $scopes) = @$case;
    my $me = $client->get('/me', headers => bearer($token));
    is [$me->status, $me->json], [200, {user_id => $id, display_name => $name, scopes => $scopes}],
        "$token has its own grants";
}

my $writes = 0;
{
    package Local::Library;
    our @ISA = ('NotesDemo::Library');
    sub publish {
        my $self = shift;
        ++$writes;
        return $self->SUPER::publish(@_);
    }
}
my $member = NotesDemo::Member->new(identity => 'test', display_name => 'Tester');
my $store = NotesDemo::TokenStore->new(
    'write-only' => {user => $member, scopes => ['notes:write']},
    'case-reader' => {user => $member, scopes => ['Notes:Read']},
);
my $library = Local::Library->new;
my $instrumented = NotesDemo::build_app($store, $library);
$client = PAGI::Test::Client->new(app => $instrumented);
is $client->get('/notes/export/other')->status, 404;
is $client->get('/me/other')->status, 404;
is $client->post('/notes/extra', headers => bearer('alice-editor'), json => {text => 'x'})->status, 404;
is $client->options('/notes/extra')->status, 404;

for my $case (['unknown', 401], ['alice-reader', 403], ['write-only', 403]) {
    my ($token, $status) = @$case;
    my $scope = {
        type => 'http', method => 'POST', path => '/notes',
        headers => [['authorization', "Bearer $token"]],
        'pagi.connection' => PAGI::Test::ConnectionState->new,
    };
    my $reads = 0;
    my @events;
    $instrumented->($scope,
        sub { ++$reads; Future->done({type => 'http.request', body => '{', more => 0}) },
        sub { push @events, $_[0]; Future->done },
    )->get;
    is [$events[0]{status}, $reads, $writes], [$status, 0, 0], "$token refused before reads or writes";
}
my $denied = $client->post('/notes', headers => bearer('alice-reader'), body => '{');
is [$denied->status, $denied->header('WWW-Authenticate')],
    [403, 'Bearer realm="notes", error="insufficient_scope", scope="notes:read notes:write"'];
my $wrong_case = $client->get('/notes/export', headers => bearer('case-reader'));
is [$wrong_case->status, $wrong_case->header('WWW-Authenticate')],
    [403, 'Bearer realm="notes", error="insufficient_scope", scope="notes:read"'];

for my $data ({}, {text => " \t"}, {text => []}, []) {
    is $client->post('/notes', headers => bearer('alice-editor'), json => $data)->status, 400;
}
is $client->post('/notes', headers => bearer('alice-editor'), body => '{')->status, 400;
is $writes, 0, 'invalid data never reaches the publisher';
my $created = $client->post('/notes', headers => bearer('alice-editor'),
    json => {text => 'First note', author_id => 'mallory'});
is [$created->status, $created->json->{author_id}, $created->json->{text}], [201, 'alice', 'First note'];
is $writes, 1;
my $notes = $client->get('/notes')->json->{notes};
is $notes->[-1], $created->json;
for my $token ('alice-reader', 'export-service') {
    my $export = $client->get('/notes/export', headers => bearer($token));
    is [$export->status, $export->json->{notes}], [200, $notes], "$token can export public notes";
}

sub connection {
    return PAGI::HTTPConnection->new(scope => {type => 'http', headers => [['authorization', "Bearer $_[0]"]]});
}
my $guest = NotesDemo::Guest->new;
my $backend = NotesDemo::token_backend($store, $guest);
is $backend->authenticate(connection('unknown'))->get->failure, 'invalid_token';
is $backend->authenticate(connection('expired-token'))->get->failure, 'expired_token';
my $store_error = bless {}, 'Local::Outage';
{
    package Local::Unavailable;
    sub find { Future->fail($store_error) }
}
my $down = bless {}, 'Local::Unavailable';
my $unavailable = NotesDemo::token_backend($down, $guest)->authenticate(connection('alice-reader'));
is dies { $unavailable->get }, exact_ref($store_error);
my $failed = NotesDemo::build_app($down, $library);
my $scope = { %{connection('alice-reader')->scope}, path => '/notes', method => 'GET',
              'pagi.connection' => PAGI::Test::ConnectionState->new };
is dies { $failed->($scope, sub { die 'read' }, sub { die 'send' })->get },
    exact_ref($store_error), 'even the public route propagates a store outage';

done_testing;

use v5.24;
use warnings;
use Test2::V0;
use Future ();
use PAGI::Middleware::MethodOverride;

sub routed_scope {
    my ($mw, $scope, $changed) = @_;
    my $receive = sub { die 'middleware consumed request body' };
    my $send = sub { die 'middleware sent its own event' };
    my $result;
    $mw->wrap(sub {
        my ($inner, $recv, $out) = @_;
        is $recv, exact_ref($receive), 'original receive channel';
        is $out, exact_ref($send), 'original send channel';
        $result = $inner;
        return Future->done;
    })->($scope, $receive, $send)->get;
    if ($changed) {
        isnt $result, exact_ref($scope), 'new scope for the downstream app';
        ok !exists $scope->{'pagi.original_method'}, 'original scope untouched';
        is $result->{'pagi.original_method'}, $scope->{method}, 'records original method as received';
    } else {
        is $result, exact_ref($scope), 'passes through original scope';
    }
    return $result;
}

my $header = 'X-Http-Method-Override';
my $mw = PAGI::Middleware::MethodOverride->new;
for my $case (
    ['single header wins',            'post', [[$header, 'put']], '_method=DELETE', 'PUT'],
    ['repeated header uses query',    'POST', [[$header, 'PUT'], [lc $header, 'PUT']], '_method=PATCH', 'PATCH'],
    ['empty header decides',          'POST', [[$header, '']], '_method=DELETE', undef],
    ['disallowed header decides',     'POST', [[$header, 'GET']], '_method=DELETE', undef],
    ['query uses last decoded value', 'POST', [], '_method=DELETE;%5Fmethod=p%61tch', 'PATCH'],
    ['no override',                   'POST', [], '', undef],
    ['source must be POST',           'GET', [[$header, 'PUT']], '_method=DELETE', undef],
    ['outside default target list',   'POST', [], '_method=TRACE', undef],
) {
    my ($label, $method, $headers, $query, $target) = @$case;
    subtest $label => sub {
        my $scope = { type => 'http', method => $method, headers => $headers, query_string => $query };
        my $result = routed_scope($mw, $scope, defined $target);
        is $result->{method}, $target // $method, 'downstream method';
        is $scope->{method}, $method, 'upstream method';
    };
}

for my $type (qw(websocket sse lifespan)) {
    routed_scope($mw, { type => $type, method => 'POST', query_string => '_method=DELETE' }, 0);
}

my $custom = { type => 'http', method => 'POST', query_string => 'verb=get',
    headers => [['x-verb', 'put']] };
my %config = (param => 'verb', header => 'X-Verb', allowed_methods => [qw(get put)]);
is routed_scope(PAGI::Middleware::MethodOverride->new(%config, check_header => 0), $custom, 1)->{method},
    'GET', 'query alone with an explicitly configured target';
is routed_scope(PAGI::Middleware::MethodOverride->new(%config, check_param => 0), $custom, 1)->{method},
    'PUT', 'header alone with a custom name';
routed_scope(PAGI::Middleware::MethodOverride->new(%config, check_param => 0),
    { %$custom, headers => [] }, 0);
subtest 'only query fallback needs a connection' => sub {
    no warnings 'redefine', 'once';
    local *PAGI::HTTPConnection::new = sub { die 'unnecessary query work' };
    for my $value ('put', '', 'GET', '0') {
        my $scope = {type => 'http', method => 'POST', headers => [[$header, $value]],
            query_string => '_method=DELETE'};
        my $changed = $value eq 'put';
        is routed_scope($mw, $scope, $changed)->{method}, $changed ? 'PUT' : 'POST';
    }
    routed_scope($mw, {type => 'http', method => 'POST'}, 0);
    routed_scope(PAGI::Middleware::MethodOverride->new(%config, check_param => 0), $custom, 1);
    routed_scope(PAGI::Middleware::MethodOverride->new(%config, check_param => 0, check_header => 0),
        $custom, 0);
};

for my $key (qw(check_form body_buffer)) {
    like dies { PAGI::Middleware::MethodOverride->new($key => 0) }, qr/$key.*never reads the body/,
        "explains removed option $key";
}
like dies { PAGI::Middleware::MethodOverride->new(bogus => 1) }, qr/unknown option 'bogus'/, 'unknown option';

package Local::Override {
    use parent -norequire, 'PAGI::Middleware::MethodOverride';
    use Class::Tiny qw(label);
}
is(Local::Override->new(label => 'orders')->label, 'orders', 'a subclass can declare another option');

subtest 'downstream receives the body bytes in their original chunks' => sub {
    my @events = (
        { type => 'http.request', body => "\x85\xA0", more => 1 },
        { type => 'http.request', body => "\xC3\xA0\xC9", more => 0 },
    );
    my $inner = sub {
        my ($scope, $receive) = @_;
        is $scope->{method}, 'PATCH', 'override took effect';
        is $receive->()->get->{body}, "\x85\xA0", 'first chunk';
        is $receive->()->get->{body}, "\xC3\xA0\xC9", 'second chunk';
        return Future->done;
    };
    PAGI::Middleware::MethodOverride->new(app => $inner)->call(
        { type => 'http', method => 'POST', query_string => '_method=PATCH' },
        sub { Future->done(shift @events) }, sub { die 'unexpected send' },
    )->get;
};

subtest 'runnable example receives the effective method' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/middleware/method-override.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $res = $client->post('/notes/1?_method=PATCH', body => 'title=milk');
    is $res->json, {method => 'PATCH', original => 'POST'}, 'override via form action';
    $res = $client->post('/notes/1', form => {_method => 'DELETE'});
    is $res->json, {method => 'POST', original => undef}, 'a form field cannot override the method';
};
done_testing;

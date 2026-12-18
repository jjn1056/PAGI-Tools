use v5.24;
use warnings;
use Test2::V0;
use Future;
use lib 't/lib';
use PAGI::Request;

my $type = 'application/x-www-form-urlencoded';

sub request {
    my ($bytes, %args) = @_;
    return PAGI::Request->new(
        scope => {type => 'http', method => 'POST', headers => [['content-type', $type]]},
        receive => sub { Future->done({type => 'http.request', body => $bytes}) },
        %args,
    );
}

sub body_error {
    my ($future, $status, $reason) = @_;
    my $e = dies { $future->get };
    isa_ok $e, ['PAGI::Exception::RequestBody'];
    is [$e->status_code, $e->reason], [$status, $reason] if ref $e;
    return $e;
}

subtest 'form predicates inspect only Content-Type' => sub {
    for my $case (
        [['Application/X-WWW-Form-Urlencoded; charset=UTF-8'], 1, 0],
        [['Multipart/Form-Data; boundary="T:42"'], 1, 1],
        [['multipart/form-data'], 1, 1],
        [['multipart/mixed; boundary=x'], 0, 0],
        [['text/csv'], 0, 0],
        [[], 0, 0],
        [[$type, $type], 0, 0],
        [['multipart/form-data; boundary="unterminated'], 0, 0],
    ) {
        my ($types, $form, $multipart) = @$case;
        my $req = request('', scope => {type => 'http', method => 'PUT',
            headers => [map { ['Content-Type', $_] } @$types]},
            receive => sub { die 'predicates must not read the body' });
        is 0 + $req->is_form, $form;
        is 0 + $req->is_multipart, $multipart;
        ok $req->body_stream, 'body still available';
    }
};

subtest 'fields retain order, empty values and literal semicolons' => sub {
    my $req = request('tag=perl&flag&tag=pagi&&=value&empty=&zero=0&note=a;b&expr=x=y');
    my $form = $req->form_params->get;
    is [$form->flatten], [tag => 'perl', flag => '', tag => 'pagi', '' => 'value',
        empty => '', zero => '0', note => 'a;b', expr => 'x=y'];
    is $req->form_param('tag')->get, 'pagi';
    is $req->form_param('zero')->get, '0';
    is $req->form_param('absent')->get, undef;
    is $req->form_params->get, exact_ref($form);
};

subtest 'decoding modes' => sub {
    my $req = request('q=a+b%2Bc%26d%3De&x=%252B&y=%ZZ%&caf%C3%A9=%FF');
    my $e = body_error($req->form_params(strict => 1), 400, 'invalid_encoding');
    ok $e->cause if ref $e;
    is $req->form_param("caf\xc3\xa9", raw => 1, strict => 1)->get, "\xff";
    is [$req->form_params->get->flatten], [q => 'a b+c&d=e', x => '%2B', y => '%ZZ%',
        "caf\xe9" => "\x{fffd}"];
    is $req->form_params(raw => 1)->get, exact_ref($req->form_params(raw => 1, strict => 1)->get);
    my $valid = request('x=caf%C3%A9');
    my $strict = $valid->form_params(strict => 1)->get;
    is $valid->form_params(strict => 1)->get, exact_ref($strict);
    is $valid->form_param('x', strict => 1)->get, "caf\xe9";
    like dies { $req->form_params(unknown => 1)->get }, qr/Unknown option/;
};

subtest 'media type and limits' => sub {
    for my $types ([], ['application/json'], ['multipart/mixed; boundary=b'],
        ["${type}x"], [$type . '; charset="unterminated'], [$type, $type]) {
        my $req = request('', scope => {type => 'http', headers => [map {['content-type', $_]} @$types]},
            receive => sub { die 'unexpected receive' });
        body_error($req->form_params, 415, 'unsupported_media_type');
        ok $req->body_stream, 'stream still available';
    }
    my $put = request('x=1', scope => {type => 'http', method => 'PUT',
        headers => [['Content-Type', 'Application/X-WWW-Form-Urlencoded; charset=UTF-8']]});
    is $put->form_param('x')->get, '1';
    is [request('')->form_params->get->flatten], [];
    is [request('&&')->form_params(max_fields => 0)->get->flatten], [];
    is [request('x&x&&=v')->form_params(max_fields => 3)->get->flatten], [x => '', x => '', '' => 'v'];
    body_error(request('x&x&&=v')->form_params(max_fields => 2), 413, 'too_many_fields');
    body_error(request('x')->form_params(max_fields => 0), 413, 'too_many_fields');
    my @values = request('a&' x 1000)->form_params->get->get_all('a');
    is scalar(@values), 1000;
    body_error(request('a&' x 1001)->form_params, 413, 'too_many_fields');
};

subtest 'each form read enforces its own limit' => sub {
    for my $mode ({}, {raw => 1}, {strict => 1}) {
        my $req = request('tag=a&tag=b');
        my $form = $req->form_params(%$mode, max_fields => 2)->get;
        body_error($req->form_param('tag', %$mode, max_fields => 1), 413, 'too_many_fields');
        is $req->form_params(%$mode, max_fields => 2)->get, exact_ref($form);

        $req = request('tag=a&tag=b');
        body_error($req->form_params(%$mode, max_fields => 1), 413, 'too_many_fields');
        is $req->form_param('tag', %$mode, max_fields => 2)->get, 'b';
    }
};

subtest 'overlapping field limits share one receive' => sub {
    for my $order ([1, 2], [2, 1]) {
        my $pending = Future->new;
        my $pulls = 0;
        my $req = request('', receive => sub { ++$pulls; $pending });
        my %read;
        $read{$_} = $req->form_params(max_fields => $_) for @$order;
        $pending->done({type => 'http.request', body => 'tag=a&tag=b'});
        body_error($read{1}, 413, 'too_many_fields');
        is [$read{2}->get->get_all('tag')], ['a', 'b'];
        is $pulls, 1;
    }
};

{
    package Local::TempForm;
    use parent 'PAGITest::TempfileRequest';
    sub prepare_query_params { Hash::MultiValue->new(tag => 'from query hook') }
}

subtest 'one buffered upload in either order' => sub {
    for my $class ('PAGI::Request', 'Local::TempForm') {
        for my $first (qw(body form_params)) {
            my $pending = Future->new;
            my $pulls = 0;
            my $req = $class->new(scope => {type => 'http', headers => [['content-type', $type]],
                query_string => 'tag=query'}, receive => sub { ++$pulls; $pending });
            my $waiting = $req->$first;
            my $form = $req->form_params;
            my $body = $req->body;
            $pending->done({type => 'http.request', body => 'tag=body'});
            is $pulls, 1;
            is $form->get->get('tag'), 'body';
            is $body->get, 'tag=body';
            is $req->query_param('tag'), $class eq 'Local::TempForm' ? 'from query hook' : 'query';
            is $waiting->get, exact_ref($form->get) if $first eq 'form_params';
        }
        my $req = $class->new(scope => {type => 'http', headers => [['content-type', $type]]},
            receive => sub { Future->done({type => 'http.request', body => 'x=1'}) });
        my $fh = $req->body_handle->get;
        read($fh, my $prefix, 2);
        is $req->form_param('x')->get, '1';
        is tell($fh), 2, 'active handle retains its position';
    }
};

subtest 'body failures propagate' => sub {
    my @failure = ("interrupted\n", 'pagi.disconnected', 'client_closed', 'extra');
    my $req = request('', receive => sub { Future->fail(@failure) });
    is [$req->form_params->failure], \@failure;
    like dies { request('', receive => sub { Future->fail('receive failed') })->form_params->get }, qr/receive failed/;
    $req = request('');
    $req->body_stream;
    like dies { $req->form_params->get }, qr/claimed/;
    my $pending = Future->new;
    $req = request('', receive => sub { $pending });
    my $body = $req->body;
    $req->form_params->cancel;
    ok $pending->is_cancelled && $body->is_ready, 'cancellation stops the shared receive';
};

subtest 'form example' => sub {
    skip_all 'examples use Perl 5.40' if $] < 5.040;
    require PAGI::Test::Client;
    my $app = do './examples/request/form.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $reply = $client->post('/', headers => [['content-type', $type]], body => 'tag=perl&tag=pagi');
    is $reply->status, 200;
    is $reply->json, {tags => ['perl', 'pagi']};
    my $extra = $client->post('/', headers => [['content-type', $type]], body => 'tag=a&tag=b&tag=c');
    is $extra->status, 413;
};

done_testing;

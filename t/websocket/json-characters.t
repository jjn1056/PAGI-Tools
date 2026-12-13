use v5.24;
use warnings;
use Test2::V0;
use Future;
use JSON::PP ();
use Scalar::Util qw(refaddr);
use PAGI::WebSocket;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope receive_from send_to);

my $label = "caf\x{e9} \x{1f642}";
my $literal = qq({"label":"$label"});
my $scope = ws_scope();
my @sent;
my $ws = PAGI::WebSocket->new(scope => $scope, send => send_to($scope, \@sent),
    receive => receive_from($scope, map { +{type => 'websocket.receive', text => $literal} } 1..2));
$ws->accept->get;
for my $method (qw(send_json try_send_json)) {
    $ws->$method({label => $label})->get;
    is(JSON::PP->new->decode($sent[-1]{text}), {label => $label}, "$method produces JSON characters");
}
is $ws->receive_json->get, {label => $label}, 'receive_json parses incoming characters';
my @items;
$ws->each_json(sub { push @items, $_[0]; Future->done })->get;
is \@items, [{label => $label}], 'each_json parses incoming characters';
$ws->close->get;

{
    package Local::Codec;
    use parent 'JSON::PP';
    sub encode { my $self = shift; ++$self->{encodes}; $self->SUPER::encode(@_) }
    sub decode { my $self = shift; ++$self->{decodes}; $self->SUPER::decode(@_) }

    package Local::Socket;
    use parent 'PAGI::WebSocket';
    sub json_codec { $_[0]->{codec} //= Local::Codec->new->allow_nonref }
}

subtest 'all JSON helpers use the socket codec' => sub {
    my $scope = ws_scope();
    my @sent;
    my $ws = Local::Socket->new(scope => $scope, send => send_to($scope, \@sent),
        receive => receive_from($scope, map { +{type => 'websocket.receive', text => $_} }
            $literal, '{', 'null', '1'));
    $ws->accept->get;
    $ws->send_json($label)->get;
    ok $ws->try_send_json($label)->get;
    is $ws->json_codec->{encodes}, 2;
    is $ws->receive_json->get, {label => $label};
    ok $ws->receive_json->is_failed, 'direct receive propagates decode error';
    my @items;
    $ws->each_json(sub { push @items, $_[0] })->get;
    is \@items, [undef, 1], 'iteration continues after JSON null';
    is $ws->json_codec->{decodes}, 4;
    my $bad = sub {};
    ok $ws->send_json($bad)->is_failed, 'ordinary send propagates encode error';
    my @errors;
    $ws->on_error(sub { push @errors, $_[1] });
    ok !$ws->try_send_json($bad)->get, 'safe send reports failure';
    is scalar @errors, 1;
    ok defined $errors[0], 'handler receives the encoding error';
    $ws->close->get;
};

subtest 'default codec belongs to this socket' => sub {
    my $other = PAGI::WebSocket->new(scope => ws_scope(), send => sub {}, receive => sub {});
    is refaddr($ws->json_codec), refaddr($ws->json_codec), 'reused on this socket';
    isnt refaddr($ws->json_codec), refaddr($other->json_codec), 'isolated across sockets';
};
done_testing;

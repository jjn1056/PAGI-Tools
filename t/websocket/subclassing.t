use v5.24;
use warnings;
use Test2::V0;
use lib 't/lib';
use PAGITest::Connected qw(ws_scope receive_from send_to);
use PAGI::WebSocket;

{
    package Local::Room;
    use parent 'PAGI::WebSocket';
    sub prepare {
        my ($self, $args) = @_;
        $self->SUPER::prepare($args);
        $self->{room} = $self->path_param('room');
    }
    sub room { return $_[0]{room} }
}

my $scope = ws_scope(path_params => {room => 'lobby'}, state => {region => 'us'},
    query_string => 'q=lobby', headers => [['cookie', 'theme=dark']]);
my @sent;
my @args = (scope => $scope, receive => receive_from($scope), send => send_to($scope, \@sent));
my $ws = Local::Room->new(@args);
my $observer = Local::Room->new(@args);
isnt $ws, exact_ref($observer), 'new creates a fresh helper';
is [$ws->room, $ws->cookie('theme'), $ws->query_param('q')], [qw(lobby dark lobby)];
my $state = $ws->state;
is $state->get('region'), 'us';
$ws->accept->get;
$ws->close->get;
is $ws->state, exact_ref($state), 'protocol progress leaves application state alone';
my $ended = Local::Room->new(@args);
ok $ended->is_closed, 'constructed after end';
my $late;
$ended->connection->on_end(sub { ++$late });
is $late, 1, 'late registration runs at once';
done_testing;

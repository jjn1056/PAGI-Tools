use v5.24;
use warnings;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::App::Endpoint::HTTP;
use PAGI::Response::Text;

package Local::Application {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Class::Tiny qw(answer);
    sub get { $_[0]->answer }
}
package Local::Provider {
    sub new { bless { app => $_[1], conversions => 0 }, $_[0] }
    sub to_app { ++$_[0]{conversions}; return $_[0]{app} }
}
package Local::Greeting {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Class::Tiny qw(gate);
    async sub dispatch {
        my ($self, $req) = @_;
        my $name = $req->query_param('name');
        await $self->gate;
        return PAGI::Response::Text->new(content => "Hello, $name");
    }
}

like dies { Local::Application->to_app }, qr/instance/;
my $scope = {type => 'http', method => 'GET', path => '/'};
my $receive = sub { die 'unexpected receive' };
for my $use_provider (0, 1) {
    my $gate = Future->new;
    my @events;
    my $send = sub {
        push @events, $_[0]{type};
        return $gate if $_[0]{type} eq 'http.response.body';
        return Future->done;
    };
    my $calls = 0;
    my $native = async sub {
        my ($s, $r, $w) = @_;
        ++$calls;
        is $s, exact_ref($scope);
        is $r, exact_ref($receive);
        is $w, exact_ref($send);
        await $w->({type => 'http.response.start', status => 200, headers => []});
        await $w->({type => 'http.response.body', body => 'done'});
    };
    my $provider = Local::Provider->new($native);
    my $app = Local::Application->new(answer => $use_provider ? $provider : $native)->to_app;
    my $work = $app->($scope, $receive, $send);
    is \@events, [qw(http.response.start http.response.body)];
    ok !$work->is_ready, 'waits for final send';
    if ($use_provider) {
        $gate->fail("send failed\n");
        like dies { $work->get }, qr/send failed/;
    } else {
        $gate->done;
        ok $work->is_done;
    }
    is $calls, 1;
    is $provider->{conversions}, $use_provider;
}

my $gate = Future->new;
my $shared = Local::Greeting->new(gate => $gate)->to_app;
my (%work, %body);
for my $name (qw(Alice Bob)) {
    $work{$name} = $shared->({%$scope, query_string => "name=$name"}, $receive, sub {
        $body{$name} = $_[0]{body} if $_[0]{type} eq 'http.response.body';
        return Future->done;
    });
}
ok !$work{Alice}->is_ready && !$work{Bob}->is_ready;
$gate->done;
$_->get for values %work;
is \%body, {Alice => 'Hello, Alice', Bob => 'Hello, Bob'};

package Local::CountingEndpoint {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Class::Tiny { dispatches => 0 };
    async sub dispatch {
        my ($self, $req) = @_;
        $self->dispatches($self->dispatches + 1);
        return await $self->SUPER::dispatch($req);
    }
}
my $uses = 0;
my $channel = sub { ++$uses; die 'unexpected channel use' };
my $instance = Local::CountingEndpoint->new;
like dies { $instance->call({type => 'websocket'}, $channel, $channel)->get }, qr/HTTP scope/;
is $instance->dispatches, 0;
is $uses, 0;

done_testing;

package PAGI::App::Endpoint::HTTP;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Future ();
use Future::AsyncAwait;
use Scalar::Util qw(blessed);
use PAGI::Request ();
use PAGI::Response ();
use PAGI::Response::Text ();
use PAGI::Utils ();

my %handler = map { $_ => lc $_ } qw(GET HEAD POST PUT PATCH DELETE OPTIONS QUERY);

sub allowed_methods {
    my ($self) = @_;
    return sort grep {
        $_ eq 'OPTIONS' || $self->can($handler{$_}) || ($_ eq 'HEAD' && $self->can('get'))
    } keys %handler;
}

sub method_not_allowed {
    return PAGI::Response::Text->new(status => 405, content => 'Method Not Allowed');
}

# The refusal may be any app. It owns the response; dispatch owns Allow.
sub _with_allow {
    my ($answer, $allow) = @_;
    return sub {
        my ($scope, $receive, $send) = @_;
        my $app = PAGI::Utils::to_app($answer);
        return $app->($scope, $receive, sub {
            my ($event) = @_;
            if ($event->{type} eq 'http.response.start') {
                my @fields = grep { lc($_->[0]) ne 'allow' } @{$event->{headers} // []};
                $event = { %$event, headers => [@fields, ['allow', $allow]] };
            }
            return $send->($event);
        });
    };
}

async sub dispatch {
    my ($self, $request) = @_;
    my $method = $request->method;
    my @allowed = $self->allowed_methods;
    my $name = $handler{$method};
    my $refused = !defined($name) || !grep { $_ eq $method } @allowed;
    my $answer;
    if ($refused) {
        $answer = await Future->wrap(scalar $self->method_not_allowed($request, @allowed));
    } elsif ($method eq 'OPTIONS' && !$self->can('options')) {
        return PAGI::Response->new(status => 204, headers => [['allow', join(', ', @allowed)]]);
    } else {
        $name = 'get' if $method eq 'HEAD' && !$self->can('head');
        $answer = await Future->wrap(scalar $self->$name($request));
    }
    Carp::croak(ref($self) . ' handler must return a PAGI application')
        unless ref($answer) eq 'CODE' || (blessed($answer) && $answer->can('to_app'));
    return $refused ? _with_allow($answer, join(', ', @allowed)) : $answer;
}

sub to_app {
    my ($self) = @_;
    Carp::croak('to_app requires an endpoint instance') unless ref $self;
    return $self->SUPER::to_app;
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $request = PAGI::Request->new(scope => $scope, receive => $receive);
    my $answer = await $self->dispatch($request);
    my $app = PAGI::Utils::to_app($answer);
    await $app->($scope, $receive, $send);
}

1;

__END__

=head1 NAME

PAGI::App::Endpoint::HTTP - Handle HTTP requests with methods named for their verbs

=head1 SYNOPSIS

    use v5.40;
    use PAGI::App::URLMap;

    package Greeting {
        use parent 'PAGI::App::Endpoint::HTTP';
        use Future::AsyncAwait;
        use PAGI::Response::Text;

        sub get ($self, $req) {
            return PAGI::Response::Text->new(content => 'Send your name with POST');
        }

        async sub post ($self, $req) {
            my $name = await $req->form_param('name');
            return PAGI::Response::Text->new(content => 'Hello, ' . ($name // 'stranger'));
        }
    }

    my $map = PAGI::App::URLMap->new;
    $map->mount('/greeting' => Greeting->new);
    my $app = $map->to_app;

=head1 DESCRIPTION

An HTTP endpoint is a L<PAGI::App> whose handlers receive a L<PAGI::Request>
and return an application to answer it. A response is the usual choice.
A native PAGI coderef or an object with C<to_app> works too. An ordinary
method runs inline, so use an async handler and await operations that take
time. Exceptions and failed Futures propagate to the enclosing application.

The mount above shares one instance across requests to the C</greeting>
prefix. Keep configuration on that instance and per-request data in the
request or in handler locals. F<examples/endpoint/http.pl> serves a form on
GET and reads its submission on POST.

=head1 METHODS

=head2 allowed_methods

Returns a sorted list of uppercase verbs on the class or instance. Define
C<get>, C<head>, C<post>, C<put>, C<patch>, C<delete>, C<options>, or
C<query>. Inherited handlers count. C<get> also answers HEAD unless you
define C<head>. The request still reports HEAD and the server suppresses
the wire body. OPTIONS defaults to an empty 204 with an Allow header;
define C<options> to supply your own response.

=head2 dispatch($request)

Returns a Future resolving to the application chosen by the handler.
For example, a framework that already built its own Request subclass can
dispatch it and run the answer using the original channels:

    my $answer = await $endpoint->dispatch($request);
    my $app = PAGI::Utils::to_app($answer);
    await $app->($request->scope, $request->receive, $send);

=head2 call($scope, $receive, $send)

Constructs the request, awaits C<dispatch>, and runs the resulting app to
completion. C<< $endpoint->to_app >> supplies the usual PAGI coderef for
this instance.

=head2 method_not_allowed($request, @allowed)

Returns the answer for an unsupported method. The default is a plain-text
405. A subclass can return an application or a Future of one:

    sub method_not_allowed ($self, $req, @allowed) {
        return PAGI::Response::JSON->new(status => 405,
            content => { error => 'Unsupported method', allowed => \@allowed });
    }

The endpoint sets one Allow header on the outgoing refusal using its own
method list. An explicit C<options> handler owns its headers.

=cut

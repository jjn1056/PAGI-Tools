#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Future::AsyncAwait;
use Future;

use lib 'lib';
use lib 't/lib';
use PAGI::WebSocket;
use PAGITest::Connected qw(ws_scope receive_from);

subtest 'each_message is the callback interface' => sub {
    ok !PAGI::WebSocket->can($_), "no $_" for qw(on_message on run);
};

subtest 'a message exception fails the loop directly' => sub {
    my $scope = ws_scope();
    my $ws = PAGI::WebSocket->new(scope => $scope, send => sub { Future->done },
        receive => receive_from($scope, {type => 'websocket.receive', text => 'hello'}));
    $ws->accept->get;
    my @errors;
    $ws->on_error(sub { push @errors, @_ });
    is dies { $ws->each_message(sub { die "handler failed\n" })->get }, "handler failed\n";
    is \@errors, [];
};

subtest 'try_send waits for error handlers in order and warns if one fails' => sub {
    { package Local::Socket; use parent 'PAGI::WebSocket' }
    {
        package Local::HandlerError;
        use overload bool => sub { 0 }, '""' => sub { "second failed\n" }, fallback => 1;
    }
    my $error = bless {}, 'Local::SendError';
    my $ws = Local::Socket->new(scope => ws_scope(), receive => sub { die },
        send => sub { $_[0]{type} eq 'websocket.send' ? Future->fail($error) : Future->done });
    $ws->accept->get;
    my $gate = Future->new;
    my (@first, @second, @order, @warnings);
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    $ws->on_error(async sub {
        @first = @_;
        # Mutating a handler's arguments must not change the next handler's.
        $_[0] = undef;
        $_[1] = 'handled';
        push @order, 'first';
        await $gate;
        die "handler failed\n";
    });
    $ws->on_error(sub {
        @second = @_;
        push @order, 'second';
        die bless {}, 'Local::HandlerError';
    });
    my $send = $ws->try_send_text('hello');
    is \@first, [exact_ref($ws), exact_ref($error)];
    is \@order, ['first'];
    ok !$send->is_ready;
    $gate->done;
    ok !$send->get;
    is \@order, ['first', 'second'];
    is \@second, [exact_ref($ws), exact_ref($error)];
    is \@warnings, [
        match(qr/Local::Socket on_error callback error: handler failed/),
        match(qr/Local::Socket on_error callback error: second failed/),
    ];
    $ws->connection->_mark_complete;
    ok !$ws->try_send_text('late')->get;
    is \@order, ['first', 'second'];
};

done_testing;

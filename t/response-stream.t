use v5.24;
use warnings;
use utf8;
use Test2::V0;
use Future;
use Future::AsyncAwait;
use PAGI::Test::Client;
use Test::Lib;
use PAGITest::LowercaseHeaders;

use PAGI::Response::Stream;

# Serves a response for one GET, as a strict server would.
sub get { PAGI::Test::Client->new(app => $_[0])->get('/') }

# The headers the response sent: all but the Date the client adds, as a server does.
sub sent_headers { [grep { $_->[0] ne 'date' } @{ $_[0]->header_pairs }] }

# A $send that records each event with the Future it returned, which the
# test settles: a server that takes its time.
sub recording_send {
    my @sent;
    return (sub { push @sent, { event => $_[0], future => Future->new }; $sent[-1]{future} }, \@sent);
}

# Calls a response with a recording $send and a connection still open;
# returns call's Future, what was sent, and the connection.
sub call_recorded {
    my ($response) = @_;
    require PAGI::Test::ConnectionState;
    my ($send, $sent) = recording_send();
    my $connection = PAGI::Test::ConnectionState->new;
    my $scope = { type => 'http', method => 'GET', 'pagi.connection' => $connection };
    my $call = $response->call($scope, sub { Future->new }, $send);
    return ($call, $sent, $connection);
}

# What each recorded event was, in a word or two.
sub sent_kinds {
    my ($sent) = @_;
    return [map {
        my $e = $_->{event};
        $e->{type} eq 'http.response.start' ? 'start'
            : $e->{type} eq 'http.response.body' ? ($e->{more} ? "body $e->{body}" : 'end')
            : $e->{type}
    } @$sent];
}

# A producer records the outcome it receives after the response's last send.
{
    package Local::TrackedBody;
    use parent -norequire, 'PAGI::Response::Stream::Producer';
    sub close {
        my ($self, $outcome) = @_;
        ++$self->{closes};
        ${ $self->{outcome_ref} } = $outcome;
        return $self->{closing} // Future->done;
    }
}

sub tracked {
    my ($outcome_ref, $code) = @_;
    my $body = Local::TrackedBody->from_code($code);
    $body->{outcome_ref} = $outcome_ref;
    return $body;
}

$SIG{ALRM} = sub { die "stream test timed out\n" };
alarm 30;

{
    package Local::WaitingSource;
    sub next_chunk { $_[0]{read} }
}

for my $case (qw(disconnect_future end_future clean)) {
    subtest "a dying $case observer cannot prevent producer cleanup" => sub {
        my ($outcome, @warnings);
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my $source = bless { read => Future->new }, 'Local::WaitingSource';
        my $body = tracked(\$outcome, sub { $_[0]->pipe_from($source) });
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(body => $body));
        my $method = $case eq 'clean' ? 'end_future' : $case;
        my $observer = $conn->$method->on_done(sub { die "observer exploded\n" });
        my $sibling = $conn->$method;
        my $ended = 0;
        $conn->on_end(sub { ++$ended });
        is dies {
            $case eq 'clean' ? $conn->_mark_complete : $conn->_mark_disconnected('client_closed');
        }, undef, 'observer exception contained';
        ok !$source->{read}->is_ready && !$call->is_ready, 'pending read remains owned';
        $source->{read}->done('late');
        ok $call->is_done, 'application resumed';
        ok $sibling->is_done, 'another observer of the same signal also resumes';
        is $ended, 1, 'other observers still run';
        is $body->{closes}, 1;
        is $outcome, $case eq 'clean' ? 'finished' : 'disconnected';
        is $sent, [];
        is \@warnings, [match qr/observer exploded/];
    };
}

for my $failed (0, 1) {
    subtest "the middleware audit outlives the client (failure=$failed)" => sub {
        my $outcome;
        my $body = tracked(\$outcome, sub { $_[0]->write('first') });
        $body->{closing} = Future->new;
        my ($call, $sent, $connection) = call_recorded(PAGI::Response::Stream->new(body => $body));
        $sent->[0]{future}->done;
        my $audit = $sent->[1]{future};
        $connection->_mark_disconnected('client_closed');
        ok !$call->is_ready && !$audit->is_ready && !defined $outcome, 'still owns the send';
        my $error = bless {}, 'Local::AuditError';
        $failed ? $audit->fail($error) : $audit->done;
        is $outcome, $failed ? 'failed' : 'disconnected';
        ok !$call->is_ready, 'waiting for cleanup';
        $body->{closing}->done;
        if ($failed) { is scalar $call->failure, exact_ref($error) }
        else { ok $call->is_done }
        is $body->{closes}, 1;
        is sent_kinds($sent), ['start', 'body first'];
    };
}

{
    package Local::PlainResult;
    sub produce { return 1 }
    sub close { return }
    package Local::PlainRead;
    sub next_chunk { return 'bytes' }
    sub next_item { return 'item' }
}

subtest 'each producer operation must return a Future' => sub {
    my $bad = bless {}, 'Local::PlainResult';
    my $conn = PAGI::Test::ConnectionState->new;
    my $call;
    my $warnings = warnings {
        $call = PAGI::Response::Stream->new(body => $bad)->call(
            {type => 'http', 'pagi.connection' => $conn},
            sub { die 'unexpected receive' }, sub { Future->done });
    };
    ok $call->is_failed, 'a plain result cannot complete production';
    like $warnings, [qr/close failed/], 'a plain close result is reported';
    my $source = bless {}, 'Local::PlainRead';
    for my $response (
        PAGI::Response::Stream->new(body => sub { $_[0]->pipe_from($source) }),
        PAGI::Response::Stream->new(body => PAGI::Response::Stream::Producer->from_items($source)),
    ) {
        my ($work, $events) = call_recorded($response);
        ok $work->is_failed, 'a plain read result fails before sending';
        is $events, [];
    }
};

subtest 'body: code, required' => sub {
    like dies { PAGI::Response::Stream->new }, qr/\Abody must be a producer callback or an object with a produce method/, 'none: says what to give';
    like dies { PAGI::Response::Stream->new(body => 'abc') }, qr/\Abody must be a producer callback or an object with a produce method/, 'not code: the same';
    ok !PAGI::Response::Writer->can('on_close'), 'cleanup belongs to producers';
    my $body = async sub { };
    my $prepared = PAGI::Response::Stream->new(body => $body)->body;
    can_ok $prepared, 'produce';
    ok $prepared->produce(undef)->is_done, 'the prepared body runs the original callback';
};

subtest 'what the body writes, then the end when it returns' => sub {
    my $res = get(PAGI::Response::Stream->new(content_type => 'text/plain', body => async sub {
        my ($writer) = @_;
        await $writer->write('a');
        await $writer->write('b');
    }));
    is $res->status, 200, 'status 200';
    is $res->content, 'ab', 'each write, in order';
    ok $res->body_complete, 'and the end';
    is sent_headers($res), [['content-type', 'text/plain']], 'no Content-Length: the length is not known';
};

subtest 'a Content-Length you give is sent as given' => sub {
    my $res = get(PAGI::Response::Stream->new(headers => [['Content-Length', 2]], body => async sub {
        await $_[0]->write('ab');
    }));
    is sent_headers($res), [['content-length', 2]], 'yours';
    is $res->content, 'ab', 'and the body';
};

subtest 'a body that writes nothing: the start and the end' => sub {
    my $res = get(PAGI::Response::Stream->new(status => 202, body => async sub { }));
    is [$res->status, $res->content], [202, ''], 'the status, no body';
    ok $res->body_complete, 'complete';
};

subtest 'the start goes out with the first write; an empty write sends nothing' => sub {
    my $gate = Future->new;
    my ($call, $sent) = call_recorded(PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        await $writer->write('');
        await $gate;
        await $writer->write('a');
    }));
    is sent_kinds($sent), [], 'an empty write: nothing, not even the start';
    $gate->done;
    is sent_kinds($sent), ['start'], 'the first write: the start first';
    $sent->[0]{future}->done;
    is sent_kinds($sent), ['start', 'body a'], 'then its chunk';
    $sent->[1]{future}->done;
    is sent_kinds($sent), ['start', 'body a', 'end'], 'the body returned: the end';
    $sent->[2]{future}->done;
    ok $call->is_done, 'call is done once the end has gone';
};

subtest 'a producer sets headers on the head for this request' => sub {
    my @counts = (1, 0);
    my $response = PAGI::Response::Stream->new(headers => [['x-export', 'rows']], body => async sub {
        my ($writer) = @_;
        my $count = shift @counts;
        await $writer->write('');
        $writer->head->add('x-total-count', $count);
        await $writer->write("row\n") if $count;
    });

    my ($rows, $first) = call_recorded($response);
    my ($empty, $second) = call_recorded($response);
    for my $call ($rows, $empty) {
        die $call->failure if $call->is_failed;
    }
    is sent_kinds($first), ['start'], 'first request is waiting on its start';
    is sent_kinds($second), ['start'], 'an empty result also sends its start';
    is $first->[0]{event}{headers}, [['x-export', 'rows'], ['x-total-count', 1]], 'one row';
    is $second->[0]{event}{headers}, [['x-export', 'rows'], ['x-total-count', 0]], 'zero rows';
    is $response->headers, [['x-export', 'rows']], 'the shared response keeps its prepared headers';

    $second->[0]{future}->done;
    is sent_kinds($second), ['start', 'end'], 'empty result sends only the end';
    $second->[1]{future}->done;
    $first->[0]{future}->done;
    $first->[1]{future}->done;
    is sent_kinds($first), ['start', "body row\n", 'end'], 'the other request sends its row';
    $first->[2]{future}->done;
    ok $rows->is_done && $empty->is_done, 'both requests finish';
};

subtest 'writes not awaited go out in the order made, after one start' => sub {
    my ($call, $sent) = call_recorded(PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        my @writes = map { $writer->write($_) } qw(a b c);
        await Future->wait_all(@writes);
        $_->get for @writes;
    }));
    $sent->[0]{future}->done;
    is sent_kinds($sent), ['start', 'body a', 'body b', 'body c'], 'one start, then each in call order';
    $_->{future}->done for @$sent[1 .. 3];
    $sent->[4]{future}->done;
    ok $call->is_done, 'then the end, and call is done';
};

subtest 'one failed write does not cancel a sibling audit or start cleanup' => sub {
    my $outcome;
    my $body = tracked(\$outcome, async sub {
        my ($writer) = @_;
        my @writes = map { $writer->write($_) } qw(first second);
        await Future->wait_all(@writes);
        $_->get for @writes;
    });
    my ($call, $sent) = call_recorded(PAGI::Response::Stream->new(body => $body));
    $sent->[0]{future}->done;
    is sent_kinds($sent), ['start', 'body first', 'body second'];
    $sent->[1]{future}->fail("first failed\n");
    ok !$sent->[2]{future}->is_ready && !$call->is_ready && !defined $outcome;
    $sent->[2]{future}->done;
    is [$outcome, $body->{closes}], ['failed', 1];
    is scalar $call->failure, "first failed\n";
};

subtest 'a pipe send fails before the next read, and a failing close only warns' => sub {
    my $source = bless {chunks => [Future->done('one'), 'never']}, 'Local::Chunks';
    my $outcome;
    my $body = tracked(\$outcome, sub { $_[0]->pipe_from($source) });
    $body->{closing} = Future->new;
    my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(body => $body));
    $sent->[0]{future}->done;
    $conn->_mark_disconnected('client_closed');
    $sent->[1]{future}->fail("send failed\n");
    is $source->{chunks}, ['never'];
    is $outcome, 'failed';
    ok !$call->is_ready;
    is warnings { $body->{closing}->fail("close failed\n") },
        ["Local::TrackedBody close failed: close failed\n"];
    is scalar $call->failure, "send failed\n";
};

subtest 'a required operation is still owned after disconnect' => sub {
    for my $fail (0, 1) {
        my $required = Future->new;
        my $outcome;
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(
            body => tracked(\$outcome, sub { $required })));
        $conn->_mark_disconnected('client_closed');
        ok !$required->is_ready && !$call->is_ready && !defined $outcome;
        $fail ? $required->fail("required\n") : $required->done;
        is $outcome, $fail ? 'failed' : 'disconnected';
        if ($fail) { is scalar $call->failure, "required\n" }
        else { ok $call->is_done }
        is $sent, [], 'no fallback response';
    }
};

subtest 'pipe pulls only after a write and joins a pending read before or after a chunk' => sub {
    for my $started (0, 1) {
        my $read = Future->new;
        my @chunks = ($started ? (Future->done(''), Future->done('0')) : (), $read, 'never');
        my $source = bless {chunks => \@chunks}, 'Local::Chunks';
        my $outcome;
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(
            body => tracked(\$outcome, sub { $_[0]->pipe_from($source) })));
        if ($started) {
            $sent->[0]{future}->done;
            is sent_kinds($sent), ['start', 'body 0'];
            is scalar @chunks, 2, 'no read ahead';
            $sent->[1]{future}->done;
        }
        is scalar @chunks, 1, 'the pending read has started';
        $conn->_mark_disconnected('client_closed');
        ok !$read->is_ready && !$call->is_ready;
        $read->done('late');
        ok $call->is_done;
        is $outcome, 'disconnected';
        is sent_kinds($sent), $started ? ['start', 'body 0'] : [];
        is \@chunks, ['never'];
    }
};
{
    package Local::Chunks;
    sub next_chunk { shift @{$_[0]{chunks}} }
}

subtest 'finish checks the connection after the terminal body and awaits trailers' => sub {
    for my $left (0, 1) {
        my $outcome;
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(
            has_trailers => 1, body => tracked(\$outcome, async sub { return })));
        $sent->[0]{future}->done;
        $conn->_mark_disconnected('client_closed') if $left;
        $sent->[1]{future}->done;
        if ($left) {
            ok $call->is_done;
            is $outcome, 'disconnected';
            is sent_kinds($sent), ['start', 'end'];
        } else {
            ok !$call->is_ready && !defined $outcome;
            $sent->[2]{future}->fail("trailer broke\n");
            is $outcome, 'failed';
            is scalar $call->failure, "trailer broke\n";
        }
    }
};

subtest 'write_text: characters as UTF-8' => sub {
    my $text = "Zoë 🌍";
    my $res = get(PAGI::Response::Stream->new(body => async sub { await $_[0]->write_text($text) }));
    is $res->content, "Zo\xc3\xab \xf0\x9f\x8c\x8d", 'encoded';
    is $text, "Zoë 🌍", 'your string untouched';
    is get(PAGI::Response::Stream->new(body => async sub { await $_[0]->write("Grüße") }))->content, "Gr\xfc\xdfe",
        'write, given characters below 256: single bytes, Latin-1, as the POD warns';

    my $error;
    get(PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        $error = dies { $writer->write_text("\x{D800}") };
    }));
    like $error, qr/UTF-8/, 'text UTF-8 cannot carry croaks at the call';
};

subtest 'write_item: what format_item makes of the item' => sub {
    {
        package Local::Lines;
        use parent -norequire, 'PAGI::Response::Stream';
        sub format_item { my ($self, $item) = @_; return "$item\n" }
    }
    my $body = async sub {
        my ($writer) = @_;
        for my $item (qw(a b)) { await $writer->write_item($item) }
    };
    is get(Local::Lines->new(body => $body))->content, "a\nb\n", 'a subclass formats each item';
    is get(PAGI::Response::Stream->new(body => $body))->content, 'ab', 'a plain Stream writes the item as it is';
};

subtest "connection: the request's pagi.connection" => sub {
    my $given;
    my ($call, $sent, $connection) = call_recorded(PAGI::Response::Stream->new(body => async sub { $given = $_[0]->connection }));
    is $given, exact_ref($connection), 'the one in the scope';
};

subtest 'writer_class: a subclass gives the body a writer of its own' => sub {
    {
        package Local::LoudWriter;
        use parent -norequire, 'PAGI::Response::Writer';
        sub new {
            my $self = shift->SUPER::new(@_);
            $self->{encoding} = 'uppercase';
            return $self;
        }
        sub run_body {
            my ($self, $body) = @_;
            $self->set_trailers([['x-encoding', $self->{encoding}]]);
            return $self->SUPER::run_body($body);
        }
        sub write { my ($self, $bytes) = @_; return $self->SUPER::write(uc $bytes) }
    }
    {
        package Local::LoudStream;
        use parent -norequire, 'PAGI::Response::Stream';
        sub writer_class { 'Local::LoudWriter' }
    }
    my $given;
    my $res = get(Local::LoudStream->new(has_trailers => 1, body => async sub {
        my ($writer) = @_;
        $given = ref $writer;
        await $writer->write('abc');
    }));
    is $given, 'Local::LoudWriter', 'the body gets the class it names';
    is $res->content, 'ABC', 'and its write is the one used';
    is $res->trailer_pairs, [['x-encoding', 'uppercase']], 'new and run_body drive the custom writer';
    is(PAGI::Response::Stream->writer_class, 'PAGI::Response::Writer', 'by default, PAGI::Response::Writer');
};

subtest 'pipe_from: every chunk of a source until undef, waiting on each' => sub {
    {
        package Local::Source;
        sub next_item { die "a writer reads chunks\n" }
        sub new { my ($class, @chunks) = @_; return bless [@chunks], $class }
        sub next_chunk { my ($self) = @_; return shift(@$self) // Future->done(undef) }
    }
    my $late = Future->new;
    my $source = Local::Source->new(Future->done('a'), Future->done('b'), Future->done(''), $late, Future->done(undef), 'never');
    my $stream = PAGI::Test::Client->new(app => PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        await $writer->pipe_from($source);
        await $writer->write('!');
    }))->stream('/');
    is [map { $stream->receive_chunk } 1 .. 2], ['a', 'b'], 'chunks as they come, Futures waited for, the empty one skipped';
    $late->done('c');
    is [map { $stream->receive_chunk } 1 .. 3], ['c', '!', undef], 'until undef, then the body goes on';
    is $source, ['never'], 'nothing pulled after the undef';
};

subtest 'pipe_from via owns the write and paces the next read' => sub {
    my $gate = Future->new;
    my $source = Local::Source->new(map { Future->done($_) } ('', '0', "\xc3", "\xa9", undef));
    my @seen;
    my $stream = PAGI::Test::Client->new(app => PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        await $writer->pipe_from($source, via => async sub {
            my ($bytes) = @_;
            push @seen, $bytes;
            await $writer->write($bytes eq '0' ? 'zero' : $bytes);
            await $gate if $bytes eq '0';
        });
        await $writer->write('!');
    }))->stream('/');

    is $stream->receive_chunk, 'zero', 'only the callback writes';
    is \@seen, ['0'], 'empty chunks skipped';
    is scalar @$source, 3, 'no read ahead while the callback is busy';
    $gate->done;
    is [map { $stream->receive_chunk } 1 .. 4], ["\xc3", "\xa9", '!', undef],
        'split bytes stay intact and EOF leaves room for a final write';
    is \@seen, ['0', "\xc3", "\xa9"];
};

for my $when (qw(immediate after_disconnect)) {
    subtest "pipe_from via propagates a callback failure ($when)" => sub {
        my $source = Local::Source->new(Future->done('first'), Future->done('second'));
        my $pending = Future->new;
        my $outcome;
        my $body = tracked(\$outcome, sub {
            return $_[0]->pipe_from($source, via => sub {
                die "write failed\n" if $when eq 'immediate';
                return $pending;
            });
        });
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(body => $body));
        if ($when eq 'after_disconnect') {
            $conn->_mark_disconnected('client_closed');
            ok !$pending->is_ready && !$call->is_ready && !defined $outcome;
            $pending->fail("write failed\n", 'archive', 42);
        }
        is $sent, [], 'no default write';
        is scalar @$source, 1, 'no second read';
        is $outcome, 'failed';
        is $body->{closes}, 1, 'owner cleans up once';
        is [$call->failure], $when eq 'immediate' ? ["write failed\n"] : ["write failed\n", 'archive', 42];
    };
}

subtest 'pipe_from leaves cleanup to the source owner' => sub {
    {
        package Local::ClosableSource;
        use parent -norequire, 'Local::Source';
        sub close { push @{$_[0]}, 'closed'; return Future->done }
    }
    my $source = Local::ClosableSource->new(Future->done('a'), Future->done('b'));
    my $res = get(PAGI::Response::Stream->new(body => async sub {
        await $_[0]->pipe_from($source);
    }));
    is $res->content, 'ab', 'all chunks were written';
    is [@$source], [], 'the writer left the source open';
};

{
    package Local::SelfPipe;
    sub produce {
        my ($self, $writer) = @_;
        return $writer->pipe_from($self);
    }
    sub next_chunk { return $_[0]{read} // Future->done(undef) }
    sub close {
        my ($self, $outcome) = @_;
        push @{ $self->{closed} }, $outcome;
        return $self->{closing} // Future->done;
    }
}

subtest 'self-piping receives one close for every stream outcome' => sub {
    for my $outcome (qw(finished failed disconnected)) {
        my $producer = bless { read => Future->new, closing => Future->new,
            closed => [] }, 'Local::SelfPipe';
        my $connection = PAGI::Test::ConnectionState->new;
        my $call = PAGI::Response::Stream->new(body => $producer)->call(
            { type => 'http', method => 'GET', 'pagi.connection' => $connection },
            sub { Future->new }, sub { Future->done });

        if ($outcome eq 'finished') {
            $producer->{read}->done(undef);
        } elsif ($outcome eq 'failed') {
            $producer->{read}->fail("cursor lost\n");
        } else {
            $connection->_mark_disconnected('client_closed');
            ok !$producer->{read}->is_ready && !$call->is_ready, 'pending read remains owned';
            $producer->{read}->done('late');
        }

        is $producer->{closed}, [$outcome], "$outcome reaches the producer";
        ok !$call->is_ready, 'the request waits for close';
        $producer->{closing}->done;
        is $producer->{closed}, [$outcome], 'pipe_from does not close the producer again';
        if ($outcome eq 'failed') {
            is scalar $call->failure, "cursor lost\n", 'the read error survives cleanup';
        } else {
            ok $call->is_done, 'the request completed';
        }
    }
};

{
    package Local::CursorOwner;
    sub produce { my ($self, $writer) = @_; return $writer->pipe_from($self->{cursor}) }
    sub close { my ($self, $outcome) = @_; return $self->{cursor}->close($outcome) }
}

subtest 'a separate cursor is closed once by its owner' => sub {
    my $piped = Local::ClosableSource->new(Future->done('a'));
    my $res = get(PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        await $writer->pipe_from($piped);
        await $writer->pipe_from($piped);
    }));
    is $res->content, 'a', 'the cursor is drained';
    is [@$piped], [], 'piping twice never closes a borrowed source';

    my $owned = Local::ClosableSource->new(Future->done('b'));
    $res = get(PAGI::Response::Stream->new(body => bless({ cursor => $owned }, 'Local::CursorOwner')));
    is $res->content, 'b', 'the producer drains its cursor with pipe_from';
    is [@$owned], ['closed'], 'only the producer closes it';
};

subtest 'trailers: the last set on the writer follows the body' => sub {
    my $res;
    my $warnings = warnings {
        $res = get(PAGI::Response::Stream->new(has_trailers => 1, body => async sub {
            my ($writer) = @_;
            $writer->set_trailers([['x-status', 'pending']]);
            await $writer->write('a');
            $writer->set_trailers([['x-status', 'ok']]);
        }));
    };
    is $warnings, [], 'a complete response: no warnings';
    is [$res->content, $res->trailer_pairs], ['a', [['x-status', 'ok']]], 'the body, then its trailers';
    ok(PAGI::Response::Stream->new(has_trailers => 1, body => async sub { })->has_trailers, 'has_trailers: declared');
    ok(!PAGI::Response::Stream->new(body => async sub { })->has_trailers, 'and not, unless declared');

    my $rows = 0;
    $warnings = warnings {
        $res = get(PAGI::Response::Stream->new(has_trailers => 1, body => async sub {
            my ($writer) = @_;
            for my $row (1 .. 5) {
                if ($row > 2) {
                    $writer->set_trailers([['x-status', 'truncated']]);
                    return;
                }
                await $writer->write($row);
            }
            $writer->set_trailers([['x-status', 'complete']]);
        }));
    };
    is [$res->content, $res->trailer_pairs], ['12', [['x-status', 'truncated']]], 'an early return ends it, with its trailers';

    $warnings = warnings {
        $res = get(PAGI::Response::Stream->new(has_trailers => 1, body => async sub {
            await $_[0]->write('a');
            return [['x-status', 'ignored']];
        }));
    };
    is $warnings, [], 'none set: still complete';
    is $res->trailer_pairs, [], 'the callback return value is ignored';
};

subtest 'a 204 with trailers: the body runs, and the end and the trailers go' => sub {
    my ($ran, $res);
    my $warnings = warnings {
        $res = get(PAGI::Response::Stream->new(status => 204, has_trailers => 1, body => async sub {
            $ran = 1;
            await $_[0]->write('dropped');
            $_[0]->set_trailers([['x-status', 'ok']]);
        }));
    };
    ok $ran, 'the body ran';
    is [$res->status, $res->content], [204, ''], 'a 204, its body dropped by the server';
    is $warnings, [], 'complete: the end and the trailers went';
};

subtest 'disconnect interrupts only a disposable wait' => sub {
    my $waiting = Future->new;
    my $outcome;
    my $stream = PAGI::Test::Client->new(app => PAGI::Response::Stream->new(body => tracked(\$outcome, async sub {
        my ($writer) = @_;
        await $writer->write('a');
        $writer->connection->on_end(sub { $waiting->done(undef) });
        await $waiting;
        await $writer->write('never') if $writer->is_connected;
    })))->stream('/');
    is $stream->receive_chunk, 'a', 'a chunk';
    $stream->close;
    ok $waiting->is_done, 'the owner woke its pending read';
    is $stream->response->content, 'a', 'nothing after';
    is $outcome, 'disconnected', 'outcome: disconnected';
};

for my $method (qw(write write_text write_item)) {
    for my $guard (0, 1) {
        for my $suspend (0, 1) {
            subtest "$method stops after one chunk (guard=$guard suspend=$suspend)" => sub {
                my $conn = PAGI::Test::ConnectionState->new;
                my $gate = Future->new;
                my $late = Future->new;
                my @failure = ("client left\n", 'pagi.disconnected', 'client_closed');
                my ($attempts, $outcome, @sent) = (0);
                my $body = tracked(\$outcome, async sub {
                    my ($writer) = @_;
                    while ($attempts < 1000) {
                        last if $guard && !$writer->is_connected;
                        ++$attempts;
                        await $writer->$method('x');
                    }
                });
                my $call = PAGI::Response::Stream->new(body => $body)->call(
                    {type => 'http', method => 'GET', 'pagi.connection' => $conn},
                    sub { die }, sub {
                        return $late unless $conn->is_connected;
                        push @sent, $_[0]{type};
                        if (@sent == 2) {
                            local $conn->{_defer_notifications} = 1;
                            $conn->_mark_disconnected('client_closed');
                            return $gate if $suspend;
                        }
                        return Future->done;
                    });
                if ($suspend) {
                    ok !$call->is_ready && !$gate->is_ready;
                    $gate->done;
                }
                $conn->_deliver_notifications;
                if ($guard) {
                    ok $call->is_done;
                } else {
                    ok !$call->is_ready, 'late send is pending';
                    $late->fail(@failure);
                    is [$call->failure], \@failure, 'late send stops the unguarded loop';
                }
                is $attempts, $guard ? 1 : 2;
                is \@sent, [qw(http.response.start http.response.body)];
                is [$outcome, $body->{closes}], ['disconnected', 1];
            };
        }
    }
}

subtest 'a different reason in the same category is still a failure' => sub {
    my $outcome;
    my @other = ("upstream failed\n", 'pagi.disconnected', 'app_abort');
    my $body = tracked(\$outcome, async sub {
        my ($writer) = @_;
        await $writer->write('hello');
        await Future->fail(@other);
    });
    my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(body => $body));
    $sent->[0]{future}->done;
    $conn->_mark_disconnected('client_closed');
    $sent->[1]{future}->done;
    is $outcome, 'failed';
    is [$call->failure], \@other;
    is sent_kinds($sent), ['start', 'body hello'];
};

subtest 'a body that returns once the client has gone, before the news: disconnected, no end' => sub {
    {   # the POD's SUBCLASSING example
        package Polite::Writer;
        use parent -norequire, 'PAGI::Response::Writer';
        use Future::AsyncAwait;
        async sub write {
            my ($self, $bytes) = @_;
            return 0 if defined $self->connection->disconnect_reason;
            await $self->SUPER::write($bytes);
            return 1;
        }
        package Polite::Stream;
        use parent -norequire, 'PAGI::Response::Stream';
        sub writer_class { 'Polite::Writer' }
    }
    my $connection = PAGI::Test::ConnectionState->new;
    my ($sends, $outcome) = (0);
    my @sent;
    my $send = sub {
        push @sent, $_[0];
        if (++$sends == 3) {
            local $connection->{_defer_notifications} = 1;
            $connection->_mark_disconnected('client_closed');
        }
        return Future->done;
    };
    my $call = Polite::Stream->new(body => tracked(\$outcome, async sub {
        my ($writer) = @_;
        my $n = 0;
        while (await $writer->write($n++)) { }
    }))->call({ type => 'http', method => 'GET', 'pagi.connection' => $connection }, sub { Future->new }, $send);
    ok $call->is_done, 'the body returned, and call is done';
    is $outcome, 'disconnected', 'disconnected, though the news has not come';
    is scalar(grep { !$_->{more} && $_->{type} eq 'http.response.body' } @sent), 0, 'and no end was sent';
    $connection->_deliver_notifications;
};

subtest 'a body cancelled from outside: the call fails, outcome failed' => sub {
    my ($outcome, $held);
    my ($call, $sent, $connection) = call_recorded(PAGI::Response::Stream->new(body => tracked(\$outcome, sub {
        return $held = Future->new;      # the body's own Future, which the test holds
    })));
    ok !$call->is_ready, 'the body is running';
    $held->cancel;                       # something other than the client cancels it
    ok $call->is_failed, 'the call fails at once, not at the end of the scope';
    like scalar $call->failure, qr/cancelled/,
        'naming the cancellation';
    is $outcome, 'failed', 'outcome: failed';
    ok $connection->is_connected, 'and the scope is still open';
};

for my $fail (0, 1) {
    subtest "a held lazy start settles before cleanup (failure=$fail)" => sub {
        my $outcome;
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(
            body => tracked(\$outcome, sub { $_[0]->write('a') })));
        $conn->_mark_disconnected('client_closed');
        my $start = $sent->[0]{future};
        ok !$call->is_ready && !$start->is_ready && !defined $outcome;
        $fail ? $start->fail("start failed\n") : $start->done;
        if ($fail) {
            is scalar $call->failure, "start failed\n";
            is sent_kinds($sent), ['start'];
        } else {
            is sent_kinds($sent), ['start', 'body a'];
            ok !$call->is_ready && !defined $outcome;
            my @failure = ("client left\n", 'pagi.disconnected', 'client_closed');
            $sent->[1]{future}->fail(@failure);
            is [$call->failure], \@failure;
        }
        is $outcome, $fail ? 'failed' : 'disconnected';
    };
}

# The body completes on an open scope; the response does not: the outcome
# reports the response, not the body.
subtest 'the body returns, then the client leaves while the start is still being sent: disconnected' => sub {
    my $outcome;
    my ($call, $sent, $connection) = call_recorded(
        PAGI::Response::Stream->new(body => tracked(\$outcome, async sub { })),
    );
    is sent_kinds($sent), ['start'], 'the body returned; the ending\'s start, still pending';
    $connection->_mark_disconnected('client_closed');
    # A server settles sends made around a close; settle each as it comes.
    while (my ($pending) = grep { !$_->{future}->is_ready } @$sent) { $pending->{future}->done }
    ok $call->is_done, 'call is done, not failed';
    is $outcome, 'disconnected', 'disconnected, though the body completed';
};

subtest 'a body that writes nothing: one start, one end, no length, finished' => sub {
    my $outcome;
    my ($call, $sent) = call_recorded(PAGI::Response::Stream->new(body => tracked(\$outcome, async sub { })));
    $sent->[0]{future}->done;
    $sent->[1]{future}->done;
    is sent_kinds($sent), ['start', 'end'], 'a start, then the end';
    ok !(grep { $_->[0] eq 'content-length' } @{ $sent->[0]{event}{headers} }), 'no Content-Length';
    is $outcome, 'finished', 'finished';
    ok $call->is_done, 'call is done';
};

subtest 'HEAD: the body runs, and the client gets the headers and no body' => sub {
    my ($ran, $outcome);
    my $res = PAGI::Test::Client->new(app => PAGI::Response::Stream->new(content_type => 'text/plain', body => tracked(\$outcome, async sub {
        my ($writer) = @_;
        $ran = 1;
        await $writer->write('abc');
    })))->head('/');
    ok $ran, 'the body ran';
    is [$res->status, $res->content, $res->header('content-type')], [200, '', 'text/plain'], 'the headers, no body';
    is $outcome, 'finished', 'finished';
};

subtest 'a client that left before call: the body never runs, nothing is sent' => sub {
    my $ran = 0;
    my $response = PAGI::Response::Stream->new(body => async sub { $ran++; await $_[0]->write('a') });
    my $stream = PAGI::Test::Client->new(app => async sub {
        my ($scope, $receive, $send) = @_;
        await $scope->{'pagi.connection'}->disconnect_future;   # the client leaves first
        await $response->call($scope, $receive, $send);
    })->stream('/');
    $stream->close;
    is $ran, 0, 'the body never ran';
    my $captured = $stream->response;
    is [$captured->status, $captured->body, $captured->disconnect_reason],
        [undef, '', 'client_closed'], 'the departure is recorded with no status or bytes';
};

subtest 'the body dies: call fails with its error, no end' => sub {
    my $outcome;
    my $res = get(PAGI::Response::Stream->new(body => tracked(\$outcome, async sub {
        die "broke\n";
    })));
    is [$res->status, $res->exception], [500, "broke\n"], 'before any write: no start went, so the 500 can';
    is $outcome, 'failed', 'outcome: failed';

    $res = PAGI::Test::Client->new(app => PAGI::Response::Stream->new(body => async sub {
        await $_[0]->write('a');
        die "broke\n";
    }))->stream('/')->response;
    is [$res->status, $res->content], [200, 'a'], 'after a write: what was sent';
    ok !$res->body_complete, 'and no end';
    is $res->exception, "broke\n", 'the error unchanged';
};

{
    package Local::CloseableChunks;
    sub next_chunk { return $_[0]{read} // Future->done(undef) }
    sub close {
        my ($self, $outcome) = @_;
        push @{ $self->{calls} }, [$self->{name}, $outcome];
        return $self->{gate} // Future->done;
    }
}

subtest 'an inline body borrows its source without transferring cleanup' => sub {
    my @calls;
    my $source = bless {
        name => 'cursor', read => Future->new, gate => Future->new, calls => \@calls,
    }, 'Local::CloseableChunks';
    my $connection = PAGI::Test::ConnectionState->new;
    my (@sent, $writer);
    my $call = PAGI::Response::Stream->new(body => async sub {
        ($writer) = @_;
        await $writer->pipe_from($source);
    })->call({ type => 'http', method => 'GET', 'pagi.connection' => $connection },
        sub { Future->new }, sub { push @sent, $_[0]; Future->done });
    is \@sent, [], 'the first read is pending before the headers';
    is $writer->outcome, undef, 'the writer has no outcome during production';
    $connection->_mark_disconnected('client_closed');
    ok !$source->{read}->is_ready && !$call->is_ready, 'pending read remains owned';
    $source->{read}->done('late');
    is \@calls, [], 'no automatic source cleanup';
    is \@sent, [], 'no empty response';
    is $writer->outcome, 'disconnected';
    ok $call->is_done;
};

{
    package Local::MultiSourceProducer;
    use Future::AsyncAwait;
    async sub produce {
        my ($self, $writer) = @_;
        for my $source (@{ $self->{sources} }) {
            push @{$self->{acquired}}, $source;
            await $writer->pipe_from($source);
            last unless $writer->is_connected;
        }
    }
    async sub close {
        my ($self, $outcome) = @_;
        push @{ $self->{calls} }, ['producer', $outcome];
        await $self->{gate} if $self->{gate};
        for my $source (@{ $self->{acquired} || [] }) {
            eval { await $source->close($outcome); 1 } or warn $@;
        }
    }
}

subtest 'a failed final send closes the producer first, then each source in order' => sub {
    my @calls;
    my @sources = map {
        bless { name => $_, calls => \@calls, gate => Future->new }, 'Local::CloseableChunks'
    } qw(first second);
    my $body = bless { sources => \@sources, calls => \@calls, gate => Future->new }, 'Local::MultiSourceProducer';
    my ($call, $sent) = call_recorded(PAGI::Response::Stream->new(body => $body));
    $sent->[0]{future}->done;
    is sent_kinds($sent), ['start', 'end'], 'the final send is pending';
    is \@calls, [], 'no cleanup yet';
    $sent->[1]{future}->fail("final send broke\n");
    is \@calls, [['producer', 'failed']], 'producer close starts first';
    ok !$call->is_ready, 'the response waits for the producer';
    $body->{gate}->done;
    is \@calls, [['producer', 'failed'], ['first', 'failed']], 'first piped source closes next';
    my $warnings = warnings { $sources[0]{gate}->fail("cleanup broke\n") };
    like $warnings, [qr/cleanup broke/], 'the failed close is reported';
    is \@calls, [[producer => 'failed'], [first => 'failed'], [second => 'failed']], 'the second source still closes';
    ok !$call->is_ready, 'the response waits for the last close';
    $sources[1]{gate}->done;
    is scalar $call->failure, "final send broke\n", 'the original send error propagates after cleanup';
};

subtest 'a producer releases just the sources acquired through the failure' => sub {
    for my $index (0, 1) {
        my @calls;
        my @sources = map { bless {name => $_, calls => \@calls}, 'Local::CloseableChunks' } qw(first second);
        $sources[$index]{read} = Future->fail("cursor lost\n");
        my $body = bless {sources => \@sources, calls => \@calls}, 'Local::MultiSourceProducer';
        my ($call, $sent) = call_recorded(PAGI::Response::Stream->new(body => $body));
        is scalar $call->failure, "cursor lost\n";
        is \@calls, [[producer => 'failed'], [first => 'failed'], ($index ? ([second => 'failed']) : ())];
        is $sent, [];
    }
};

subtest 'two clients follow one feed; one leaves, the other keeps receiving' => sub {
    my @waiting;                       # each follower's own wait for the next message
    my $feed = PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        await $writer->write("hello\n");
        while ($writer->is_connected) {
            push @waiting, my $next = Future->new;
            my $hook = $writer->connection->on_end(sub { $next->done(undef) });
            my $item = await $next;
            $hook->remove;
            last unless $writer->is_connected;
            await $writer->write("$item\n");
        }
    });
    my $client = PAGI::Test::Client->new(app => $feed);
    my ($one, $two) = map { $client->stream('/') } 1 .. 2;
    is [map { $_->receive_chunk } $one, $two], ["hello\n", "hello\n"], 'each has the greeting';
    my $publish = sub { my ($message) = @_; $_->done($message) for grep { !$_->is_ready } splice @waiting };
    $publish->('hi');
    is [map { $_->receive_chunk } $one, $two], ["hi\n", "hi\n"], 'each gets the message';
    $one->close;
    $publish->('again');
    is $two->receive_chunk, "again\n", 'the one left keeps receiving';
    $two->close;
};

subtest 'the streaming example owns the subscription while its greeting is pending' => sub {
    plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
    my $app = do './examples/response/stream.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $greeting = "Following the feed. Publish with /publish?message=hello\n";
    for my $fail (0, 1) {
        my $connection = PAGI::Test::ConnectionState->new;
        my ($send, $sent) = recording_send();
        my $call = $app->(
            { type => 'http', method => 'GET', path => '/feed', 'pagi.connection' => $connection },
            sub { Future->new }, $send,
        );
        $sent->[0]{future}->done;
        is $sent->[1]{event}{body}, $greeting;
        my $held = $sent->[1]{future};
        is warnings { $connection->_mark_disconnected('client_closed') }, [];
        ok !$held->is_ready && !$call->is_ready, 'middleware still holds the greeting';
        like $client->get('/publish?message=hi')->content, qr/to 1 follower/;
        my $error = bless {}, 'Local::Greeting';
        my $warnings = warnings { $fail ? $held->fail($error) : $held->done };
        is $warnings, [$fail ? "feed ended: failed\n" : "feed ended: disconnected\n"];
        if ($fail) { is scalar $call->failure, exact_ref($error) }
        else { ok $call->is_done }
        is scalar @$sent, 2;
        like $client->get('/publish?message=hi')->content, qr/to 0 follower/;
    }

    my $live = $client->stream('/feed');
    is $live->receive_chunk, $greeting, 'a new follower starts with the same greeting';
    $client->get('/publish?message=Gr%C3%BC%C3%9Fe+%F0%9F%8C%8D');
    is $live->receive_chunk, "Gr\xc3\xbc\xc3\x9fe \xf0\x9f\x8c\x8d\n", 'each publication is one UTF-8 line';
    is warnings { $live->close }, ["feed ended: disconnected\n"], 'the waiting subscription closes too';
};


subtest 'the Writer batch recipe reports an audit error ahead of a disconnect' => sub {
    open my $fh, '<', $INC{'PAGI/Response/Writer.pm'} or die $!;
    my $pod = do { local $/; <$fh> };
    my ($recipe) = $pod =~ /^(    my \@writes = map .*?)\n\n/ms;
    die 'missing Writer batch example' unless $recipe;
    my $batch = eval 'async sub { my ($writer, @chunks) = @_; ' . $recipe . ' }';
    die $@ unless $batch;
    my @lost = ("gone\n", 'pagi.disconnected', 'client_closed', 'peer');
    my @audit = ("audit failed\n", 'audit', 'commit');
    for my $case (qw(first last only)) {
        my $outcome;
        my $body = tracked(\$outcome, sub { $batch->($_[0], 'a', 'b') });
        my ($call, $sent, $conn) = call_recorded(PAGI::Response::Stream->new(body => $body));
        $sent->[0]{future}->done;
        $conn->_mark_disconnected('client_closed');
        $sent->[1]{future}->fail($case eq 'first' ? @audit : @lost);
        ok !$call->is_ready && !defined $outcome, 'both writes belong to the producer';
        $sent->[2]{future}->fail($case eq 'last' ? @audit : @lost);
        is [$call->failure], $case eq 'only' ? \@lost : \@audit, "audit $case";
        is $outcome, $case eq 'only' ? 'disconnected' : 'failed';
    }
};

for my $case (qw(immediate interrupted audit complete skip)) {
    subtest "producer cleanup after $case" => sub {
        my ($outcome, $continued);
        my $body = tracked(\$outcome, async sub {
            await $_[0]->write('a');
            ++$continued;
        });
        my $close = $body->{closing} = Future->new;
        my $conn = PAGI::Test::ConnectionState->new;
        my $pending = Future->new;
        my @sent;
        my $send = sub {
            my ($event) = @_;
            push @sent, $event->{type};
            if ($event->{type} eq 'http.response.start' && $case eq 'immediate') {
                $conn->_mark_disconnected('client_closed');
            }
            return $event->{more} ? $pending : Future->done;
        };
        $conn->_mark_disconnected('client_closed') if $case eq 'skip';
        my $call = PAGI::Response::Stream->new(body => $body)->call(
            {type => 'http', 'pagi.connection' => $conn}, sub { die }, $send);
        my @failure = ("write failed\n", 'pagi.disconnected', 'client_closed', 'extra');
        if ($case eq 'skip') {
            is \@sent, [], 'no production after an early drop';
        } else {
            is \@sent, [qw(http.response.start http.response.body)], 'requested write reached sender';
            ok !defined $outcome, 'no close while send pending';
            $conn->_mark_disconnected('client_closed') unless $case eq 'complete' || $case eq 'immediate';
            if ($case eq 'complete' || $case eq 'audit') {
                $pending->done;
                ok $continued, 'settled success is unchanged';
            } else {
                $pending->fail(@failure);
                ok !$continued, 'write failure stops producer';
            }
        }
        is $outcome, $case eq 'complete' ? 'finished' : 'disconnected';
        ok !$call->is_ready, 'awaiting close';
        if ($case eq 'complete' || $case eq 'interrupted') {
            @failure = ("cleanup failed\n", 'cleanup', 'subscription');
            $close->fail(@failure);
        } else {
            $close->done;
        }
        is $body->{closes}, 1;
        if ($case eq 'audit' || $case eq 'skip') { ok $call->is_done }
        else { is [$call->failure], \@failure, 'preserves full failure' }
    };
}

alarm 0;
done_testing;

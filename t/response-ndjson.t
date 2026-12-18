use v5.24;
use warnings;
use utf8;
use Test2::V0;
$SIG{ALRM} = sub { die "response test timed out\n" };
alarm 30;
use Future;
use Scalar::Util ();
use Future::AsyncAwait;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use Test::Lib;
use PAGITest::LowercaseHeaders;

use PAGI::Response::NDJSON;

# Serves a response for one GET, as a strict server would.
sub get { PAGI::Test::Client->new(app => $_[0])->get('/') }

# A body writing each of @items, then returning.
sub writes {
    my @items = @_;
    return async sub {
        my ($writer) = @_;
        for my $item (@items) { await $writer->write_item($item) }
    };
}

{
    package Local::Point;
    sub new     { my ($class, %xy) = @_; bless {%xy}, $class }
    sub TO_JSON { my ($self) = @_; return [ $self->{x}, $self->{y} ] }
}

{
    package Local::Sorted;
    use parent -norequire, 'PAGI::Response::NDJSON';
    sub json_encoder { return JSON::MaybeXS->new(utf8 => 1, allow_nonref => 1, canonical => 1) }
}

subtest 'one JSON value a line' => sub {
    my $res = get(PAGI::Response::NDJSON->new(body => writes({ a => 1 }, "line\nbreak", undef)));
    is $res->status, 200, 'status 200';
    is $res->header('content-type'), 'application/x-ndjson', 'the NDJSON type';
    is [split /\n/, $res->content, -1], ['{"a":1}', '"line\nbreak"', 'null', ''],
        'three lines: a newline in a string stays escaped, undef is null';
};

subtest 'characters, sent as UTF-8' => sub {
    my $res = get(PAGI::Response::NDJSON->new(body => writes({ city => 'Zürich' })));
    is $res->content, qq({"city":"Z\xc3\xbcrich"}\n), 'the UTF-8 bytes';
};

{
    package Local::FriendlyNDJSON;
    use parent -norequire, 'PAGI::Response::NDJSON';
    sub encode_json {
        my ($self, $data) = @_;
        my $json = eval { $self->SUPER::encode_json($data) };
        return $json if defined $json;
        die "Send plain data ($@)";
    }
}

subtest 'encode_json: the hook each item is encoded through' => sub {
    my $res = PAGI::Test::Client->new(app => Local::FriendlyNDJSON->new(body => writes({ ok => 1 }, Local::Point->new)))
        ->stream('/')->response;
    is $res->content, qq({"ok":1}\n), 'items encode as before';
    like $res->exception, qr/\ASend plain data \(encountered object '/, "and a subclass says its own thing on failure";
};

subtest 'json_encoder: a subclass picks its settings' => sub {
    my $res = get(Local::Sorted->new(body => writes({ b => 2, a => 1 }, q{plain})));
    is $res->content, qq({"a":1,"b":2}\n"plain"\n), q{canonical key order from the override, and an item that is not a reference};
};

{
    package Local::Items;    # a pull source of items: asked for the next one, undef when there are no more
    sub new { my ($class, %args) = @_; return bless { calls => 0, closed => 0, %args }, $class }
    sub next_item {
        my ($self) = @_;
        $self->{calls}++;
        die "cursor lost\n" if $self->{dies_at} && $self->{calls} == $self->{dies_at};
        my $item = shift @{ $self->{items} };
        return $self->{pending} = Future->new if $self->{gate} && $self->{calls} == $self->{gate};
        return Future->done($item);
    }

    package Local::ClosingItems;
    use parent -norequire, 'Local::Items';
    sub close { my ($self, @given) = @_; $self->{closed}++; $self->{given} = [@given]; return Future->done }
}

subtest 'an item that is not plain data ends the stream failed' => sub {
    my $items = Local::ClosingItems->new(items => [{ ok => 1 }, Local::Point->new(x => 1, y => 2)]);
    # stream, not get: get answers any failure before the end with its 500.
    my $res = PAGI::Test::Client->new(app => PAGI::Response::NDJSON->new(items => $items))->stream('/')->response;
    is $items->{given}, ['failed'], 'an object, even with TO_JSON: outcome failed, not converted';
    is $res->content, qq({"ok":1}\n), 'the items before it were sent';
    like $res->exception, qr/\Aencountered object '/, "and the encoder's own error";

    $items = Local::ClosingItems->new(items => [sub { 'a code reference' }]);
    $res = get(PAGI::Response::NDJSON->new(items => $items));
    is $items->{given}, ['failed'], 'a code reference: outcome failed';
    ok defined $res->exception, 'and the error reaches the caller';
};

# Calls a response with a connection still open and a $send that records.
sub recorded {
    my ($response, $connection) = @_;
    my @sent;
    my $call = $response->call({ type => 'http', method => 'GET', 'pagi.connection' => $connection // PAGI::Test::ConnectionState->new },
        sub { Future->new }, sub { push @sent, $_[0]; Future->done });
    return ($call, \@sent);
}

subtest 'items, an array: one line per write' => sub {
    my $response = PAGI::Response::NDJSON->new(items => [{ a => 1 }, 'Zürich', undef, 7, [1, 2]]);
    is $response->headers, [['content-type', 'application/x-ndjson']], 'streams without a calculated length';
    my ($call, $sent) = recorded($response);
    ok $call->is_done, 'the stream completes';
    is [map { $_->{body} // 'start' } @$sent], ['start', qq({"a":1}\n), qq("Z\xc3\xbcrich"\n), "null\n", "7\n", "[1,2]\n", ''],
        'each write carries one UTF-8 line, including null for undef';
    is get(PAGI::Response::NDJSON->new(items => []))->content, '', 'no items: an empty body';
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => [{ ok => 1 }, Local::Point->new]));
    like $call->failure, qr/\Aencountered object '/, 'encoding fails when the stream reaches the bad item';
    is [map { $_->{body} // 'start' } @$sent], ['start', qq({"ok":1}\n)], 'only the preceding line was sent';
    is get(Local::Sorted->new(items => [{ b => 2, a => 1 }]))->content, qq({"a":1,"b":2}\n), "a subclass's encoder is used";
    is get(PAGI::Response::NDJSON->new(items => [{ a => 1 }], filename => 'rows.ndjson'))->header('content-disposition'),
        'attachment; filename="rows.ndjson"', 'and it is a download like any other';
};

{
    package Local::TiedRows;
    sub TIEARRAY  { bless { fetched => [] }, $_[0] }
    sub FETCHSIZE { 2 }
    sub FETCH {
        my ($self, $index) = @_;
        push @{ $self->{fetched} }, $index;
        return { id => $index };
    }
}

subtest 'an export can supply its exact NDJSON byte length' => sub {
    my $expected = qq("Z\xc3\xbcrich"\n7\n);
    for my $items (['Zürich', 7], Local::Items->new(items => ['Zürich', 7])) {
        my $res = get(PAGI::Response::NDJSON->new(items => $items,
            headers => [['Content-Length', length($expected)]]));
        is $res->header('content-length'), length($expected), 'preserves the supplied byte count';
        is $res->content, $expected, 'each UTF-8 record includes its newline';
    }
};

subtest 'a tied array is fetched at the pace of the writes' => sub {
    my $rows = tie my @rows, 'Local::TiedRows';
    my $response = PAGI::Response::NDJSON->new(items => \@rows);
    is $rows->{fetched}, [], 'construction fetches no rows';

    my $first_write = Future->new;
    my @chunks;
    my $call = $response->call(
        { type => 'http', method => 'GET', 'pagi.connection' => PAGI::Test::ConnectionState->new },
        sub { Future->new }, sub {
            my ($event) = @_;
            if ($event->{type} eq 'http.response.body') {
                push @chunks, $event->{body};
                return $first_write if @chunks == 1;
            }
            return Future->done;
        },
    );
    is \@chunks, [qq({"id":0}\n)], 'the first write is pending';
    is $rows->{fetched}, [0], 'the second row is still untouched';
    $first_write->done;
    ok $call->is_done, 'the stream completes';
    is $rows->{fetched}, [0, 1], 'each row fetched once';
    is \@chunks, [qq({"id":0}\n), qq({"id":1}\n), ''], 'two lines and the end';
    is get($response)->content, qq({"id":0}\n{"id":1}\n), 'serving again starts at the first row';
};

subtest 'disconnect stops a lazy array before fetching another value' => sub {
    my $rows = tie my @rows, 'Local::TiedRows';
    my $conn = PAGI::Test::ConnectionState->new;
    my $held = Future->new;
    my $call = PAGI::Response::NDJSON->new(items => \@rows)->call(
        {type => 'http', method => 'GET', 'pagi.connection' => $conn},
        sub { die }, sub { $_[0]{more} ? $held : Future->done });
    $conn->_mark_disconnected('client_closed');
    ok !$held->is_ready && !$call->is_ready;
    $held->done;
    ok $call->is_done;
    is $rows->{fetched}, [0];
    is get(PAGI::Response::NDJSON->new(items => [undef, 0]))->content, "null\n0\n";
};

subtest 'items, a source: asked for each item until undef, each written as it comes' => sub {
    my $source = Local::Items->new(items => [{ id => 1 }, 'two', 0, '', [3]]);
    my $response = PAGI::Response::NDJSON->new(items => $source);
    is $response->headers, [['content-type', 'application/x-ndjson']], 'no length: it is not known';
    my ($call, $sent) = recorded($response);
    is [map { $_->{body} // 'start' } @$sent], ['start', qq({"id":1}\n), qq("two"\n), qq(0\n), qq(""\n), qq([3]\n), ''],
        'a body event an item, any JSON value; 0 and the empty string are items; then the end';
    is $source->{calls}, 6, 'asked until it gave undef, and not again';

    my $nulls = Local::Items->new(items => [1, undef, 3]);
    is get(PAGI::Response::NDJSON->new(items => $nulls))->content, "1\n", 'undef is the end, so a source cannot send a null line';
    is get(PAGI::Response::NDJSON->new(items => [1, undef, 3]))->content, "1\nnull\n3\n", 'an array can';

    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1, 2])));
    is [map { $_->{body} // 'start' } @$sent], ['start', "1\n", "2\n", ''], 'next_item returns Futures: each is waited for, and one of undef ends it';
    is get(Local::Sorted->new(items => Local::Items->new(items => [{ b => 2, a => 1 }])))->content, qq({"a":1,"b":2}\n), "a subclass's encoder is used";

    my $connection = PAGI::Test::ConnectionState->new;
    my $waiting = Local::Items->new(items => [1, 2, 3], gate => 2);
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => $waiting), $connection);
    is [map { $_->{body} // 'start' } @$sent], ['start', "1\n"], 'the start goes with the first item';
    $connection->_mark_disconnected('client_closed');
    ok !$waiting->{pending}->is_ready && !$call->is_ready, 'the in-flight read remains owned';
    $waiting->{pending}->done(2);
    is [$call->is_done, scalar @$sent, $waiting->{calls}], [1, 2, 2], 'nothing more is sent, and the source is not asked again';

    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1], dies_at => 1)));
    is [$call->failure, scalar @$sent], ["cursor lost\n", 0], 'a source that dies before its first item: call fails, and nothing was sent';
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1, 2], dies_at => 2)));
    is [$call->failure, map { $_->{type} } @$sent], ["cursor lost\n", 'http.response.start', 'http.response.body'],
        'one that dies later: what was sent stays sent, and no end goes';
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1, Local::Point->new(x => 1, y => 2)])));
    like [$call->failure]->[0], qr/\Aencountered object '/, 'an item JSON cannot carry fails the stream there, with the encoder\'s error';
};

{
    package Local::Claim;
    use Future::AsyncAwait;
    async sub next_item {
        my ($self) = @_;
        push @{$self->{log}}, 'claim';
        await $self->{gate};
        push @{$self->{log}}, 'record';
        return {id => 7};
    }
    sub stop { die "the adapter cannot stop this claim\n" }
    sub close {
        my ($self, $outcome) = @_;
        push @{$self->{log}}, "close $outcome";
        return $self->{cleanup};
    }
}

subtest 'a cursor can finish recording a claim before cleanup on disconnect' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $cursor = bless {gate => Future->new, cleanup => Future->new}, 'Local::Claim';
    my ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => $cursor), $conn);
    $conn->_mark_disconnected('client_closed');
    is $cursor->{log}, ['claim'];
    ok !$cursor->{gate}->is_ready;
    $cursor->{gate}->done;
    is $cursor->{log}, ['claim', 'record', 'close disconnected'];
    is $sent, [];
    ok !$call->is_ready;
    $cursor->{cleanup}->done;
    ok $call->is_done;
};

subtest 'a late cursor failure after disconnect still reaches the owner' => sub {
    my $conn = PAGI::Test::ConnectionState->new;
    my $cursor = Local::ClosingItems->new(items => [1], gate => 1);
    my ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => $cursor), $conn);
    $conn->_mark_disconnected('client_closed');
    ok !$call->is_ready && !$cursor->{closed};
    $cursor->{pending}->fail("late transaction failure\n");
    is scalar $call->failure, "late transaction failure\n";
    is $cursor->{closed}, 1;
    is $cursor->{given}, ['failed'];
    is $sent, [];
};

subtest 'items, a source with a close: closed once, however the stream ends' => sub {
    my $finished = Local::ClosingItems->new(items => [1, 2]);
    my ($call) = recorded(PAGI::Response::NDJSON->new(items => $finished));
    is [$call->is_done, $finished->{closed}, $finished->{given}], [1, 1, ['finished']], 'finished, and told so';
    my $connection = PAGI::Test::ConnectionState->new;
    my $left = Local::ClosingItems->new(items => [1, 2, 3], gate => 2);
    ($call) = recorded(PAGI::Response::NDJSON->new(items => $left), $connection);
    is $left->{closed}, 0, 'not while it runs';
    $connection->_mark_disconnected('client_closed');
    ok !$call->is_ready && !$left->{closed}, 'close waits for the cursor';
    $left->{pending}->done(2);
    is [$call->is_done, $left->{closed}, $left->{given}], [1, 1, ['disconnected']], 'the client leaves: disconnected';
    my $failed = Local::ClosingItems->new(items => [1, 2], dies_at => 2);
    ($call) = recorded(PAGI::Response::NDJSON->new(items => $failed));
    is [$call->is_failed, $failed->{closed}, $failed->{given}], [1, 1, ['failed']], 'it fails: failed';
    my $gone = PAGI::Test::ConnectionState->new;
    $gone->_mark_disconnected('client_closed');
    my $never = Local::ClosingItems->new(items => [1]);
    ($call) = recorded(PAGI::Response::NDJSON->new(items => $never), $gone);
    is [$never->{calls}, $never->{closed}, $never->{given}], [0, 1, ['disconnected']],
        'the client had gone before it began: never asked, still closed, disconnected';
    my $plain = Local::Items->new(items => [1]);
    is warnings { ($call) = recorded(PAGI::Response::NDJSON->new(items => $plain)) }, [], q{a source with no close: nothing is called, nothing warned};
    ok $call->is_done && !$plain->{closed}, q{and the stream ends as any other};
};

subtest 'a failed send closes the cursor before another item is fetched' => sub {
    my $rows = Local::ClosingItems->new(items => [1, 2]);
    my $response = PAGI::Response::NDJSON->new(items => $rows);
    my $call = $response->call(
        { type => 'http', method => 'GET', 'pagi.connection' => PAGI::Test::ConnectionState->new },
        sub { Future->new },
        sub { $_[0]{type} eq 'http.response.body' ? Future->fail("write failed\n") : Future->done },
    );
    is $call->failure, "write failed\n", 'the send error reaches the caller';
    is [$rows->{calls}, $rows->{closed}, $rows->{given}], [1, 1, ['failed']], 'one read and one close';
};

subtest 'items or body, one of them' => sub {
    my $at = qr/ at \Q${\ __FILE__}\E line/;
    like dies { PAGI::Response::NDJSON->new(items => [], body => async sub { }) }, qr/\Aitems and body are mutually exclusive$at/, 'both';
    like dies { PAGI::Response::NDJSON->new }, qr/\Abody must be a producer callback or an object with a produce method$at/,
        q{neither: Stream reports the missing body};
    like dies { PAGI::Response::NDJSON->new(items => undef) }, qr/\Aitems must be an array reference, or a source: .+$at/,
        'an explicit undef is checked as items';
    for my $bad ('abc', { a => 1 }, sub { }, bless({}, 'Local::NoItems')) {
        like dies { PAGI::Response::NDJSON->new(items => $bad) },
            qr/\Aitems must be an array reference, or a source: an object with a next_item method$at/, 'items: ' . (ref $bad || 'a string');
    }
    like dies { PAGI::Response::NDJSON->new(body => q{abc}) }, qr/\Abody must be a producer callback or an object with a produce method$at/,
        q{body is Stream's body, checked as Stream checks it};
    like dies { PAGI::Response::NDJSON->new(body => Local::Items->new(items => [1])) }, qr/\Abody must be a producer callback or an object with a produce method/,
        q{a source of items goes in items};
    is get(PAGI::Response::NDJSON->new(body => writes({ a => 1 }, undef)))->content, qq({"a":1}\nnull\n), 'the code form writes items still, null included';
};

{
    package Local::Lines;    # a source of chunks: bytes that are NDJSON already, as an upstream stream relayed
    sub new { my ($class, @chunks) = @_; return bless { chunks => [@chunks], closed => 0 }, $class }
    sub next_chunk { return Future->done(shift @{ $_[0]{chunks} }) }
    sub close { $_[0]{closed}++; return Future->done }
}

{
    package Local::DualSource;
    use parent -norequire, 'Local::Items';
    sub next_chunk { return Future->done(shift @{ $_[0]{chunks} }) }
}

subtest 'items reads values and pipe_from reads bytes' => sub {
    my $source = Local::DualSource->new(items => ['item'], chunks => [qq("chunk"\n)]);
    my $items = PAGI::Response::NDJSON->new(items => $source);
    my $bytes = PAGI::Response::NDJSON->new(body => async sub { await $_[0]->pipe_from($source) });
    can_ok $_->body, 'produce' for ($items, $bytes);
    is get($items)->content, qq("item"\n), 'items pulls and encodes the JSON value';
    is get($bytes)->content, qq("chunk"\n), 'pipe_from relays the chunk unchanged';
};

subtest "body can pipe preformatted NDJSON or write items" => sub {
    my $upstream = Local::Lines->new(qq({"a":1}\n{"b"), qq(:2}\n));
    like dies { PAGI::Response::NDJSON->new(body => $upstream) }, qr/producer callback or an object with a produce method/,
        'a next_chunk-only object is refused as a body';
    my $response = PAGI::Response::NDJSON->new(body => async sub { await $_[0]->pipe_from($upstream) });
    isa_ok $response, 'PAGI::Response::Stream';
    my ($call, $sent) = recorded($response);
    is [map { $_->{body} // 'start' } @$sent], ['start', qq({"a":1}\n{"b"), qq(:2}\n), ''],
        'a next_chunk source: its bytes as given, not encoded again, whatever the chunk boundaries';
    is [$response->headers, $upstream->{closed}], [[['content-type', 'application/x-ndjson']], 0], 'typed as NDJSON, no length, source still borrowed';
    is get(PAGI::Response::NDJSON->new(body => writes({ a => 1 }, 'two')))->content, qq({"a":1}\n"two"\n), 'code writes items, as before';
    is get(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [{ a => 1 }, 'two'])))->content, qq({"a":1}\n"two"\n),
        'and a source given as items gives items, each encoded';
    my $source = Local::Items->new(items => [1]);
    my $from_items = PAGI::Response::NDJSON->new(items => $source);
    can_ok $from_items->body, 'produce';
    is $source->{calls}, 0, 'preparing it reads no items';
    can_ok $response->body, 'produce';
    can_ok(PAGI::Response::NDJSON->new(items => [1, 2])->body, 'produce');
};

{
    package Local::Numbered;    # a format of NDJSON's own, with an argument of its own that format_item uses
    use parent -norequire, 'PAGI::Response::NDJSON';
    sub prepare { my ($self, $args) = @_; $self->{from} = $args->{from}; return $self->SUPER::prepare($args) }
    sub format_item { my ($self, $item) = @_; return $self->{from}++ . ' ' . $self->SUPER::format_item($item) }
}

subtest "format_item: the response's own, for every way the items come" => sub {
    is get(Local::Numbered->new(from => 5, items => ['a', 'b']))->content, qq(5 "a"\n6 "b"\n), 'an array';
    is get(Local::Numbered->new(from => 5, items => Local::Items->new(items => ['a', 'b'])))->content, qq(5 "a"\n6 "b"\n),
        "a source: this response's format_item, with what it was built with";
    is get(Local::Numbered->new(from => 5, body => writes('a', 'b')))->content, qq(5 "a"\n6 "b"\n), 'and write_item in code';
    my $unserved = Local::Numbered->new(from => 1, items => Local::Items->new(items => []));
    Scalar::Util::weaken($unserved);
    is $unserved, undef, 'a response built with a source of items, and dropped unserved, is freed';
    my $served = Local::Numbered->new(from => 1, items => Local::ClosingItems->new(items => ['a']));
    my ($call, $sent) = recorded($served);
    is [$call->is_done, scalar @$sent], [1, 3], 'one served';
    Scalar::Util::weaken($served);
    undef $call;
    is $served, undef, 'is freed afterwards: what made its items into chunks held it only for the request';
    my $connection = PAGI::Test::ConnectionState->new;
    my $waiting = Local::Items->new(items => ['a', 'b'], gate => 2);
    my $left = Local::Numbered->new(from => 1, items => $waiting);
    ($call) = recorded($left, $connection);
    $connection->_mark_disconnected('client_closed');
    $waiting->{pending}->done("late");
    Scalar::Util::weaken($left);
    undef $call;
    is $left, undef, 'and one whose client left is freed too';
};

subtest 'the NDJSON example records the response outcome on encoding failure' => sub {
    plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
    my $app = do './examples/response/ndjson.pl' or die $@ || $!;
    my $client = PAGI::Test::Client->new(app => $app);
    my $res;
    my $warnings = warnings { $res = $client->stream('/broken')->response };
    is $res->content, qq({"ok":1}\n), 'the first row is intact';
    ok defined $res->exception, 'the invalid second row fails the request';
    is $warnings, ["broken ended: failed\n"], 'the export logs the outcome once';
};

alarm 0;
done_testing;

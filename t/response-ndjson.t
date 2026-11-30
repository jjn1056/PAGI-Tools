use v5.24;
use warnings;
use utf8;
use Test2::V0;
use Future;
use Scalar::Util ();
use Future::AsyncAwait;
use PAGI::Test::Client;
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

subtest 'an item that is not plain data ends the stream failed' => sub {
    my $outcome;
    # stream, not get: get answers any failure before the end with its 500.
    my $res = PAGI::Test::Client->new(app => PAGI::Response::NDJSON->new(body => async sub {
        my ($writer) = @_;
        $writer->on_close(sub { $outcome = $_[0]->outcome });
        await $writer->write_item({ ok => 1 });
        await $writer->write_item(Local::Point->new(x => 1, y => 2));
    }))->stream('/')->response;
    is $outcome, 'failed', 'an object, even with TO_JSON: outcome failed, not converted';
    is $res->content, qq({"ok":1}\n), 'the items before it were sent';
    like $res->exception, qr/\Aencountered object '/, "and the encoder's own error";

    undef $outcome;
    $res = get(PAGI::Response::NDJSON->new(body => async sub {
        my ($writer) = @_;
        $writer->on_close(sub { $outcome = $_[0]->outcome });
        await $writer->write_item(sub { 'a code reference' });
    }));
    is $outcome, 'failed', 'a code reference: outcome failed';
    ok defined $res->exception, 'and the error reaches the caller';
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
        return $item unless $self->{futures};
        return $self->{pending} = Future->new if $self->{gate} && $self->{calls} == $self->{gate};
        return Future->done($item);
    }

    package Local::ClosingItems;
    use parent -norequire, 'Local::Items';
    sub close { my ($self, @given) = @_; $self->{closed}++; $self->{given} = [@given]; return }
}

# Calls a response with a connection still open and a $send that records.
sub recorded {
    my ($response, $connection) = @_;
    require PAGI::Test::ConnectionState;
    my @sent;
    my $call = $response->call({ type => 'http', method => 'GET', 'pagi.connection' => $connection // PAGI::Test::ConnectionState->new },
        sub { Future->new }, sub { push @sent, $_[0]; Future->done });
    return ($call, \@sent);
}

subtest 'items, an array: all known now, sent whole with their length' => sub {
    my $response = PAGI::Response::NDJSON->new(items => [{ a => 1 }, 'Zürich', undef, 7, [1, 2]]);
    is $response->headers, [['content-length', 31], ['content-type', 'application/x-ndjson']], 'the length is known, and the type';
    my ($call, $sent) = recorded($response);
    is [map { $_->{type} } @$sent], ['http.response.start', 'http.response.body'], 'one body event, not a stream of them';
    is $sent->[1], { type => 'http.response.body', body => qq({"a":1}\n"Z\xc3\xbcrich"\nnull\n7\n[1,2]\n), more => 0 },
        'a line an item, any JSON value, as UTF-8: undef is a null line';
    is get(PAGI::Response::NDJSON->new(items => []))->content, '', 'no items: an empty body';
    like dies { PAGI::Response::NDJSON->new(items => [{ ok => 1 }, Local::Point->new(x => 1, y => 2)]) },
        qr/\Aencountered object '/, 'an item JSON cannot carry dies when you build it, before anything is sent';
    is get(Local::Sorted->new(items => [{ b => 2, a => 1 }]))->content, qq({"a":1,"b":2}\n), "a subclass's encoder is used";
    is get(PAGI::Response::NDJSON->new(items => [{ a => 1 }], filename => 'rows.ndjson'))->header('content-disposition'),
        'attachment; filename="rows.ndjson"', 'and it is a download like any other';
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

    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1, 2], futures => 1)));
    is [map { $_->{body} // 'start' } @$sent], ['start', "1\n", "2\n", ''], 'next_item may return Futures: each is waited for, and one of undef ends it';
    is get(Local::Sorted->new(items => Local::Items->new(items => [{ b => 2, a => 1 }])))->content, qq({"a":1,"b":2}\n), "a subclass's encoder is used";

    require PAGI::Test::ConnectionState;
    my $connection = PAGI::Test::ConnectionState->new;
    my $waiting = Local::Items->new(items => [1, 2, 3], futures => 1, gate => 2);
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => $waiting), $connection);
    is [map { $_->{body} // 'start' } @$sent], ['start', "1\n"], 'the start goes with the first item';
    $connection->_mark_disconnected('client_closed');
    ok $waiting->{pending}->is_cancelled, 'the client leaves: the Future the source returned is cancelled';
    is [$call->is_done, scalar @$sent, $waiting->{calls}], [1, 2, 2], 'nothing more is sent, and the source is not asked again';

    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1], dies_at => 1)));
    is [$call->failure, scalar @$sent], ["cursor lost\n", 0], 'a source that dies before its first item: call fails, and nothing was sent';
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1, 2], dies_at => 2)));
    is [$call->failure, map { $_->{type} } @$sent], ["cursor lost\n", 'http.response.start', 'http.response.body'],
        'one that dies later: what was sent stays sent, and no end goes';
    ($call, $sent) = recorded(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [1, Local::Point->new(x => 1, y => 2)])));
    like [$call->failure]->[0], qr/\Aencountered object '/, 'an item JSON cannot carry fails the stream there, with the encoder\'s error';
};

subtest 'items, a source with a close: closed once, however the stream ends' => sub {
    my $finished = Local::ClosingItems->new(items => [1, 2]);
    my ($call) = recorded(PAGI::Response::NDJSON->new(items => $finished));
    is [$call->is_done, $finished->{closed}, $finished->{given}], [1, 1, ['finished']], 'finished, and told so';
    my $connection = PAGI::Test::ConnectionState->new;
    my $left = Local::ClosingItems->new(items => [1, 2, 3], futures => 1, gate => 2);
    ($call) = recorded(PAGI::Response::NDJSON->new(items => $left), $connection);
    is $left->{closed}, 0, 'not while it runs';
    $connection->_mark_disconnected('client_closed');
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

subtest 'items or body, one of them' => sub {
    my $at = qr/ at \Q${\ __FILE__}\E line/;
    like dies { PAGI::Response::NDJSON->new(items => [], body => async sub { }) }, qr/\Agive items or body, not both: .+$at/, 'both';
    like dies { PAGI::Response::NDJSON->new }, qr/\Aitems or body is required: items => \\\@items, or a source \(an object with a next_item method\), or body => .+$at/,
        'neither: says each form, at your line';
    for my $bad ('abc', { a => 1 }, sub { }, bless({}, 'Local::NoItems')) {
        like dies { PAGI::Response::NDJSON->new(items => $bad) },
            qr/\Aitems must be an array reference, or a source: an object with a next_item method$at/, 'items: ' . (ref $bad || 'a string');
    }
    like dies { PAGI::Response::NDJSON->new(body => q{abc}) }, qr/\Abody must be a source or code: an object with a next_chunk method, .+$at/,
        q{body is Stream's body, checked as Stream checks it};
    like dies { PAGI::Response::NDJSON->new(body => Local::Items->new(items => [1])) }, qr/\Abody must be a source or code: an object with a next_chunk method, /,
        q{a source of items given as body has no next_chunk: it goes in items};
    is get(PAGI::Response::NDJSON->new(body => writes({ a => 1 }, undef)))->content, qq({"a":1}\nnull\n), 'the code form writes items still, null included';
};

{
    package Local::Lines;    # a source of chunks: bytes that are NDJSON already, as an upstream stream relayed
    sub new { my ($class, @chunks) = @_; return bless { chunks => [@chunks], closed => 0 }, $class }
    sub next_chunk { return shift @{ $_[0]{chunks} } }
    sub close { $_[0]{closed}++; return }
}

subtest "body is Stream's body: code, or a source of chunks sent as they are" => sub {
    my $upstream = Local::Lines->new(qq({"a":1}\n{"b"), qq(:2}\n));
    my $response = PAGI::Response::NDJSON->new(body => $upstream);
    isa_ok $response, 'PAGI::Response::Stream';
    my ($call, $sent) = recorded($response);
    is [map { $_->{body} // 'start' } @$sent], ['start', qq({"a":1}\n{"b"), qq(:2}\n), ''],
        'a next_chunk source: its bytes as given, not encoded again, whatever the chunk boundaries';
    is [$response->headers, $upstream->{closed}], [[['content-type', 'application/x-ndjson']], 1], 'typed as NDJSON, no length, and closed once';
    is get(PAGI::Response::NDJSON->new(body => writes({ a => 1 }, 'two')))->content, qq({"a":1}\n"two"\n), 'code writes items, as before';
    is get(PAGI::Response::NDJSON->new(items => Local::Items->new(items => [{ a => 1 }, 'two'])))->content, qq({"a":1}\n"two"\n),
        'and a source given as items gives items, each encoded';
    my $source = Local::Items->new(items => [1]);
    my $from_items = PAGI::Response::NDJSON->new(items => $source);
    is $from_items->body, exact_ref($source), 'an items source is the body, as given';
    isa_ok $from_items->stream_body, 'PAGI::Response::Stream::Items';
    isnt $from_items->stream_body, exact_ref($from_items->stream_body), 'made into a source of chunks for each request, a new one each time';
    is(PAGI::Response::NDJSON->new(body => $upstream)->stream_body, exact_ref($upstream), 'a body source is streamed as it is');
    is(PAGI::Response::NDJSON->new(items => [1, 2])->body, "1\n2\n", 'and an items array is its lines, in hand');
    is(PAGI::Response::NDJSON->new(body => $upstream)->body, exact_ref($upstream), 'a body source is the body, as given');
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
    my $waiting = Local::Items->new(items => ['a', 'b'], futures => 1, gate => 2);
    my $left = Local::Numbered->new(from => 1, items => $waiting);
    ($call) = recorded($left, $connection);
    $connection->_mark_disconnected('client_closed');
    Scalar::Util::weaken($left);
    undef $call;
    is $left, undef, 'and one whose client left is freed too';
};

done_testing;

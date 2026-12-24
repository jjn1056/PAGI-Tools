use v5.24;
use warnings;
use utf8;
use Test2::V0;
$SIG{ALRM} = sub { die "response test timed out\n" };
alarm 30;
use Encode ();
use Future;
use Future::AsyncAwait;
use Carp ();
use Scalar::Util ();
use Test::TempDir::Tiny;

use PAGI::Response;
use PAGI::Response::File;
use PAGI::Response::Filehandle;
use PAGI::Response::HTML;
use PAGI::Response::JSON;
use PAGI::Response::NDJSON;
use PAGI::Response::Redirect;
use PAGI::Response::Stream;
use PAGI::Response::Text;
use PAGI::Test::Client;
use PAGI::Test::ConnectionState;
use PAGI::Utils ();

my $dir  = tempdir();
my $path = "$dir/hundred.txt";
{ open my $out, '>:raw', $path or die "can't write $path: $!"; print {$out} 'x' x 100; close $out }

# Calls a response with a $send that records; returns call's Future and the events.
sub recorded {
    my ($response, %scope) = @_;
    my @sent;
    my $call = $response->call({ type => 'http', method => 'GET', headers => [], 'pagi.connection' => PAGI::Test::ConnectionState->new, %scope },
        sub { Future->new }, sub { push @sent, $_[0]; Future->done });
    return ($call, \@sent);
}

# One of every class, built by the class given.
my %BUILD = (
    'PAGI::Response'             => sub { $_[0]->new(content => 'abc') },
    'PAGI::Response::Text'       => sub { $_[0]->new(content => 'abc') },
    'PAGI::Response::HTML'       => sub { $_[0]->new(content => '<p>abc</p>') },
    'PAGI::Response::JSON'       => sub { $_[0]->new(content => { a => 1 }) },
    'PAGI::Response::Redirect'   => sub { $_[0]->new(url => '/there') },
    'PAGI::Response::File'       => sub { $_[0]->new(path => $path) },
    'PAGI::Response::Filehandle' => sub { open my $fh, '<:raw', $path or die $!; $_[0]->new(fh => $fh) },
    'PAGI::Response::Stream'     => sub { $_[0]->new(body => async sub { await $_[0]->write('abc') }) },
    'PAGI::Response::NDJSON'     => sub { $_[0]->new(body => async sub { await $_[0]->write_item({ a => 1 }) }) },
);

# A subclass of each, with its hooks counted and a header only a request can tell.
my %hooked;
for my $class (sort keys %BUILD) {
    (my $name = $class) =~ s/\APAGI::Response(?:::)?/Local::Hooked::/;
    no strict 'refs';
    @{"${name}::ISA"} = ($class);
    *{"${name}::send_start"} = sub { my ($self, @args) = @_; $hooked{$class}{send_start}++; return $self->$_(@args) for $class->can('send_start') };
    *{"${name}::start"} = sub {
        my ($self, $head, $scope) = @_;
        $hooked{$class}{start}++;
        $head->add('x-method', $scope->{method});
        return $self->$_($head, $scope) for $class->can('start');
    };
    $BUILD{$name} = $BUILD{$class};
}

subtest 'one override of send_start, or of start, fires on every class' => sub {
    for my $class (sort grep { !/Hooked/ } keys %BUILD) {
        (my $hooked = $class) =~ s/\APAGI::Response(?:::)?/Local::Hooked::/;
        my ($call, $sent) = recorded($BUILD{$hooked}->($hooked));
        ok $call->is_done, "$class: served" or diag $call->failure;
        is $hooked{$class}, { send_start => 1, start => 1 }, "$class: each hook ran once";
        is $sent->[0]{type}, 'http.response.start', "$class: the start first";
        is [map { $_->[1] } grep { $_->[0] eq 'x-method' } @{ $sent->[0]{headers} }], ['GET'], "$class: the header start added to the head is sent";
        is scalar(grep { $_->{type} eq 'http.response.start' } @$sent), 1, "$class: one start";
    }
    for my $request ([304 => 'if-none-match', '*'], [206 => 'range', 'bytes=0-9'], [416 => 'range', 'bytes=500-']) {
        my ($status, @header) = @$request;
        %hooked = ();
        my ($call, $sent) = recorded($BUILD{'Local::Hooked::File'}->('Local::Hooked::File'), headers => [\@header]);
        is [$sent->[0]{status}, $hooked{'PAGI::Response::File'}{send_start}], [$status, 1], "File's $status goes through send_start too";
    }
};

subtest 'File through the engine: the head adjusted, one file event or none' => sub {
    my $file = PAGI::Response::File->new(path => $path, etag => 0, headers => [['Last-Modified', 'Mon, 01 Jan 2024 00:00:00 GMT']]);
    my @mine = (['last-modified', 'Mon, 01 Jan 2024 00:00:00 GMT'], ['content-type', 'text/plain']);
    my $empty = { type => 'http.response.body', body => '', more => 0 };
    my (undef, $sent) = recorded($file);
    is $sent, [{ type => 'http.response.start', status => 200, headers => [@mine, ['content-length', 100], ['accept-ranges', 'bytes']] },
        { type => 'http.response.body', file => $path }], '200: the length and Accept-Ranges added, then the file';
    (undef, $sent) = recorded($file, headers => [['if-modified-since', 'Mon, 01 Jan 2024 00:00:00 GMT']]);
    is $sent, [{ type => 'http.response.start', status => 304, headers => [@mine] }, $empty], '304: the status changed, and an empty body, not the file';
    (undef, $sent) = recorded($file, headers => [['range', 'bytes=10-19']]);
    is $sent, [{ type => 'http.response.start', status => 206,
            headers => [@mine, ['content-length', 10], ['content-range', 'bytes 10-19/100'], ['accept-ranges', 'bytes']] },
        { type => 'http.response.body', file => $path, offset => 10, length => 10 }], '206: the range, and that part of the file';
    (undef, $sent) = recorded($file, headers => [['range', 'bytes=500-']]);
    is $sent, [{ type => 'http.response.start', status => 416,
            headers => [@mine, ['content-range', 'bytes */100'], ['content-length', 0], ['accept-ranges', 'bytes']] }, $empty],
        '416: the range it could not serve, and an empty body';
    is $file->headers, [@mine], 'and the response is as it was built';
    my ($call) = recorded(PAGI::Response::File->new(path => "$dir/nope.txt"));
    like scalar $call->failure, qr/\Acan't serve /, 'a file that is not there: call fails, before anything is sent';
};

subtest 'Stream through the engine: the start goes with the first write' => sub {
    my (@sent, $gate);
    my $send = sub { push @sent, $_[0]; Future->done };
    my $call = PAGI::Response::Stream->new(has_trailers => 1, body => async sub {
        my ($writer) = @_;
        $writer->set_trailers([['x-sum', 1]]);
        await($gate = Future->new);
        await $writer->write('a');
    })->call({ type => 'http', method => 'GET', 'pagi.connection' => PAGI::Test::ConnectionState->new }, sub { Future->new }, $send);
    is \@sent, [], 'nothing is sent before the body writes';
    $gate->done;
    is [map { $_->{type} } @sent], [qw(http.response.start http.response.body http.response.body http.response.trailers)],
        'the first write: the start, then the chunk; then the end and the trailers';
    is $sent[0]{trailers}, 1, 'the start declares the trailers';

    my ($failed, $sent) = recorded(PAGI::Response::Stream->new(body => async sub { die "no rows\n" }));
    is [$failed->failure, scalar @$sent], ["no rows\n", 0], 'a body that dies before it writes: call fails, and nothing was sent';
    ($failed, $sent) = recorded(PAGI::Response::Stream->new(has_trailers => 1, body => async sub {
        my ($writer) = @_;
        await $writer->write('a');
        $writer->set_trailers([['x-sum', 1]]);
        die "lost\n";
    }));
    is [$failed->failure, map { $_->{type} } @$sent], ["lost\n", 'http.response.start', 'http.response.body'],
        'a body that dies after setting trailers sends only the start and the chunk';
    my ($empty, $events) = recorded(PAGI::Response::Stream->new(body => async sub { }));
    is [map { $_->{type} } @$events], ['http.response.start', 'http.response.body'], 'a body that writes nothing: the start and the end';
};

{
    package Local::Does;    # a response that is only a start: new(does => sub ($head, $scope) { ... })
    use parent -norequire, 'PAGI::Response';
    sub prepare { my ($self, $args) = @_; $self->{does} = $args->{does}; return $self->SUPER::prepare($args) }
    sub start { my ($self, @args) = @_; return $self->{does}->(@args) }
}

subtest 'start: what it returns sends the body; the response sends the start' => sub {
    my $empty = { type => 'http.response.body', body => '', more => 0 };
    my ($call, $sent) = recorded(Local::Does->new(status => 201, does => sub { return undef }));
    is $sent, [{ type => 'http.response.start', status => 201, headers => [['content-length', 0]] }, $empty], 'undef: the start, and an empty body';
    ($call, $sent) = recorded(Local::Does->new(does => sub { return sub { Future->done } }));
    is [map { $_->{type} } @$sent], ['http.response.start', 'http.response.body'], 'a sender that sends nothing: the same';
    ($call, $sent) = recorded(Local::Does->new(does => sub { return sub { die "no rows\n" } }));
    is [$call->failure, scalar @$sent], ["no rows\n", 0], 'a sender that dies before it sends: call fails, and nothing was sent';
    ($call, $sent) = recorded(Local::Does->new(does => sub {
        return async sub {
            my ($send) = @_;
            await $send->({ type => 'http.response.body', body => 'a', more => 1 });
            await $send->({ type => 'http.response.body', body => 'b', more => 0 });
        };
    }));
    is [map { $_->{body} // 'start' } @$sent], ['start', 'a', 'b'], 'the start goes once, before the first body event';

    my (@sent, @futures);
    my $slow = sub { push @sent, $_[0]; push @futures, Future->new; $futures[-1] };
    $call = Local::Does->new(does => sub {
        return async sub {
            my ($send) = @_;
            my @writes = map { $send->({ type => 'http.response.body', body => $_, more => $_ ne 'c' }) } qw(a b c);
            await Future->wait_all(@writes);
            $_->get for @writes;
        };
    })->call({ type => 'http', method => 'GET' }, sub { Future->new }, $slow);
    is [map { $_->{type} } @sent], ['http.response.start'], 'body events made while the start is being sent wait for it';
    $futures[0]->done;
    is [map { $_->{body} // 'start' } @sent], ['start', 'a', 'b', 'c'], 'then go out in the order made';
    $_->done for @futures[1..3];
    ok $call->is_done;
    (@sent, @futures) = ();
    $call = PAGI::Response::Text->new(content => 'hi')->call({ type => 'http', method => 'GET' }, sub { Future->new }, $slow);
    $futures[0]->cancel;
    ok $call->is_failed, 'a start cancelled by someone else fails call, rather than leaving it waiting';
    is scalar @sent, 1, 'and no body event is sent';
};

{
    package Local::Tagged;    # JSON with an ETag of its content, and a 304 for a client that has it
    use parent -norequire, 'PAGI::Response::JSON';
    use Digest::MD5 ();
    sub start {
        my ($self, $head, $scope) = @_;
        my $etag = '"' . Digest::MD5::md5_hex($self->body) . '"';
        $head->add('etag', $etag);
        my ($theirs) = map { $_->[1] } grep { $_->[0] eq 'if-none-match' } @{ $scope->{headers} };
        return $self->SUPER::start($head, $scope) unless defined $theirs && $theirs eq $etag;
        $head->status(304);
        $head->remove('content-length');
        return undef;
    }
}

subtest 'a format that answers conditional requests needs no raw events' => sub {
    my $response = Local::Tagged->new(content => { a => 1 });
    my $first = PAGI::Test::Client->new(app => $response)->get('/');
    is [$first->status, $first->content], [200, '{"a":1}'], 'the JSON, with its ETag';
    my $again = PAGI::Test::Client->new(app => $response)->get('/', headers => { 'if-none-match' => $first->header('etag') });
    is [$again->status, $again->content, $again->header('etag')], [304, '', $first->header('etag')], 'a 304 for a client that has it';
};

{
    package Local::VersionedReport;
    use parent -norequire, 'Local::Tagged';
    use Future::AsyncAwait;

    sub start {
        my ($self, $head, $scope) = @_;
        my $sender = $self->SUPER::start($head, $scope);
        return undef unless defined $sender;
        return async sub {
            my ($send) = @_;
            my $conn = $scope->{'pagi.connection'};
            my $version = await $scope->{'example.version'};
            return unless $conn->is_connected;
            $head->set('x-report-version', $version);
            await $sender->($send);
        };
    }
}

subtest 'a synchronous start can defer its parent sender until metadata arrives' => sub {
    my $response = Local::VersionedReport->new(content => { a => 1 });
    my $version = Future->new;
    my ($call, $sent) = recorded($response, 'example.version' => $version);
    ok !$call->is_ready, 'the sender waits for the lookup';
    is $sent, [], 'even the start waits';
    $version->done('v2');
    ok $call->is_done, 'the response completes';
    is [map { $_->{type} } @$sent], [qw(http.response.start http.response.body)], 'one start, then the parent body';
    my %headers = map { @$_ } @{ $sent->[0]{headers} };
    is $headers{'x-report-version'}, 'v2', 'the start includes the lookup result';
    is $sent->[1]{body}, '{"a":1}', 'the parent sent its content';

    my $conn = PAGI::Test::ConnectionState->new;
    $version = Future->new;
    ($call, $sent) = recorded($response, 'example.version' => $version, 'pagi.connection' => $conn);
    $conn->_mark_disconnected('client_closed');
    ok !$version->is_ready && !$call->is_ready;
    $version->done('late');
    ok $call->is_done, 'the lookup finished after disconnect';
    is $sent, [], 'no fabricated start or empty body with the original length';

    $version = Future->new;
    ($call, $sent) = recorded($response, 'example.version' => $version);
    $version->fail("lookup failed\n");
    is [$call->failure, scalar @$sent], ["lookup failed\n", 0], 'a failed lookup propagates before any send';

    ($call, $sent) = recorded($response, headers => [['if-none-match', $headers{etag}]]);
    ok $call->is_done, 'a cache hit completes without a lookup';
    is [$sent->[0]{status}, $sent->[1]{body}], [304, ''], 'preserves the empty response selected by the parent';
};

{
    for my $failed (0, 1) {
        subtest "a buffered response waits for a delayed start on disconnect (failure=$failed)" => sub {
            my $conn = PAGI::Test::ConnectionState->new;
            my $start = Future->new;
            my $body = Future->new;
            my @events;
            my $call = PAGI::Response->new(content => 'abc')->call(
                { type => 'http', method => 'GET', 'pagi.connection' => $conn },
                sub { die 'unexpected receive' },
                sub { push @events, $_[0]{type}; @events == 1 ? $start : $body });
            $conn->_mark_disconnected('client_closed');
            ok !$call->is_ready && !$start->is_ready;
            $failed ? $start->fail("start failed\n") : $start->done;
            if ($failed) {
                is scalar $call->failure, "start failed\n";
                is \@events, ['http.response.start'], 'failed start prevents a body';
            } else {
                is \@events, [qw(http.response.start http.response.body)], 'requested body reached sender';
                ok !$call->is_ready;
                my @failure = ("gone\n", 'pagi.disconnected', 'client_closed', 'reply');
                $body->fail(@failure);
                is [$call->failure], \@failure, 'body failure propagated';
            }
        };
    }
}

{
    package Local::Latin1;
    use parent -norequire, 'PAGI::Response::Text';
    sub charset { return 'iso-8859-1' }

    package Local::Latin1HTML;
    use parent -norequire, 'PAGI::Response::HTML';
    sub default_charset { return 'iso-8859-1' }
}

subtest 'charset: the one a Text subclass encodes to is the one named' => sub {
    my $res = PAGI::Test::Client->new(app => Local::Latin1->new(content => "Grüße"))->get('/');
    is [$res->header('content-type'), $res->content], ['text/plain; charset=iso-8859-1', "Gr\xFC\xDFe"], 'its default type, and its bytes';
    my $html = PAGI::Test::Client->new(app => Local::Latin1HTML->new(content => '<p>Grüße</p>'))->get('/');
    is [$html->header('content-type'), $html->content], ['text/html; charset=iso-8859-1', "<p>Gr\xFC\xDFe</p>"],
        'HTML inherits the encoder and keeps its media type';
    my $override = Local::Latin1HTML->new(content => '€', charset => 'windows-1252');
    is [$override->content_type, $override->body], ['text/html; charset=windows-1252', "\x80"],
        'a constructor charset overrides the subclass default';
    like dies { Local::Latin1->new(content => '€') }, qr/does not map to/, 'unrepresentable text fails at construction';
    is(Local::Latin1->new(content => 'x', content_type => 'text/csv')->content_type, 'text/csv; charset=iso-8859-1',
        'a text type you give is labelled with its charset, not utf-8');
    is(Local::Latin1->new(content => 'x', content_type => 'text/csv; charset=utf-16')->content_type, 'text/csv; charset=utf-16',
        'one that names a charset is as given');
    is(PAGI::Response::Text->new(content => 'x', content_type => 'text/csv')->content_type, 'text/csv; charset=utf-8', 'Text itself: utf-8');
    is [PAGI::Response::Text->default_content_type, PAGI::Response::HTML->default_content_type, PAGI::Response::Text->charset],
        ['text/plain; charset=utf-8', 'text/html; charset=utf-8', 'utf-8'], 'the defaults are as they were';
};

subtest 'filename and inline: any response is a download' => sub {
    is(PAGI::Response::JSON->new(content => { a => 1 }, filename => 'export.json')->headers,
        [['content-length', 7], ['content-type', 'application/json'], ['content-disposition', 'attachment; filename="export.json"']], 'JSON');
    is(PAGI::Response::Text->new(content => 'x', content_type => 'text/csv', filename => "r\x{e9}sum\x{e9}.csv")->headers,
        [['content-length', 1], ['content-type', 'text/csv; charset=utf-8'], ['content-disposition', "attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.csv"]],
        'text, under a name that is not ASCII');
    is(PAGI::Response::Text->new(content => 'x', filename => 'notes.csv')->content_type, 'text/plain; charset=utf-8',
        "a format's own type is not the filename's to change");
    is(PAGI::Response->new(content => '%PDF', filename => 'a.pdf')->headers,
        [['content-length', 4], ['content-type', 'application/pdf'], ['content-disposition', 'attachment; filename="a.pdf"']],
        'the base has no type of its own: the filename names one');
    is(PAGI::Response->new(content => 'x', inline => 1)->headers, [['content-length', 1], ['content-disposition', 'inline']], 'inline, without a name');
    is(PAGI::Response->new(content => 'x', filename => 'a.txt', headers => [['Content-Disposition', 'inline']])->headers,
        [['content-disposition', 'inline'], ['content-length', 1], ['content-type', 'text/plain']], 'a Content-Disposition you give is the one sent');
    is(PAGI::Response::Stream->new(body => async sub { }, content_type => 'text/plain', filename => 'log.txt')->headers,
        [['content-type', 'text/plain'], ['content-disposition', 'attachment; filename="log.txt"']], 'a stream');
    is(PAGI::Response->new(content => 'x')->headers, [['content-length', 1]], 'none unless asked for');
    is(PAGI::Response->new(filename => "a\nb")->headers,
        [['content-length', 0], ['content-disposition', "attachment; filename*=UTF-8''a%0Ab"]],
        'a newline in a download name is percent-encoded');
};

{
    package Local::Traced;    # a class with headers of its own, added after its parent's
    use parent -norequire, q{PAGI::Response::Text};
    sub prepare_headers {
        my ($self, $args, %prepared) = @_;
        my $headers = $self->SUPER::prepare_headers($args, %prepared);
        PAGI::Utils::add_header_unless_present($headers, q{x-status} => $prepared{status});
        PAGI::Utils::add_header_unless_present($headers, q{x-trace} => $args->{trace});
        return $headers;
    }

    package Local::SignedRedirect;    # a subclass of a class that adds a header of its own
    use parent -norequire, q{PAGI::Response::Redirect};
    sub prepare_headers {
        my ($self, $args, %prepared) = @_;
        my $headers = $self->SUPER::prepare_headers($args, %prepared);
        PAGI::Utils::add_header_unless_present($headers, q{x-signature} => q{sig-of-} . $args->{url});
        return $headers;
    }
}

subtest q{prepare_headers: the one place a class adds its own, where there is none yet} => sub {
    is(Local::Traced->new(content => q{x}, status => 201, trace => q{t1}, filename => q{a.txt})->headers,
        [[q{content-length}, 1], [q{content-type}, q{text/plain; charset=utf-8}], [q{content-disposition}, q{attachment; filename="a.txt"}],
         [q{x-status}, 201], [q{x-trace}, q{t1}]], q{after its parent's});
    is(Local::Traced->new(content => q{x}, trace => q{t1}, headers => [[q{X-Trace}, q{mine}]])->headers,
        [[q{x-trace}, q{mine}], [q{content-length}, 1], [q{content-type}, q{text/plain; charset=utf-8}], [q{x-status}, 200]], q{yours is the one sent});
    is(Local::SignedRedirect->new(url => q{/a b})->headers, [[q{content-length}, 0], [q{location}, q{/a%20b}], [q{x-signature}, q{sig-of-/a b}]],
        q{a subclass of Redirect that adds a header through SUPER keeps the Location});
    is(Local::SignedRedirect->new(url => q{/a}, headers => [[q{Location}, q{/mine}], [q{X-Signature}, q{own}]])->headers,
        [[q{location}, q{/mine}], [q{x-signature}, q{own}], [q{content-length}, 0]], q{and a Location, or a signature, you give still wins});
    ok !PAGI::Response->can(q{own_headers}), q{one header hook: no own_headers};
};

{
    package Local::Logged;    # logs when its start runs, and returns the sender it inherits
    use parent -norequire, q{PAGI::Response::Text};
    our @log;
    sub start { my ($self, @args) = @_; push @log, q{start}; return $self->SUPER::start(@args) }
}

subtest q{start returns what sends the body, on every class; there is no send_body} => sub {
    @Local::Logged::log = ();
    my $call = Local::Logged->new(content => q{hi})->call({ type => q{http}, method => q{GET} }, sub { Future->new },
        sub { push @Local::Logged::log, $_[0]{type}; Future->done });
    is \@Local::Logged::log, [qw(start http.response.start http.response.body)], q{start runs, then the start goes just before the body event};
    my $head = PAGI::Response::Head->new(status => 200, headers => []);
    my @sent;
    PAGI::Response->new(content => q{abc})->start($head, {})->(sub { push @sent, $_[0]; Future->done });
    is \@sent, [{ type => q{http.response.body}, body => q{abc}, more => 0 }], q{the base: the body in hand, one event, the last, and no start};
    open my $fh, q{<:raw}, $path or die $!;
    @sent = ();
    PAGI::Response::Filehandle->new(fh => $fh, offset => 10, length => 5)->start($head, {})->(sub { push @sent, $_[0]; Future->done });
    is \@sent, [{ type => q{http.response.body}, fh => $fh, offset => 10, length => 5 }], q{Filehandle: the handle and its slice, and no start};
    is [grep { $_->can(q{send_body}) } map { "PAGI::Response$_" } q{}, qw(::Text ::HTML ::JSON ::NDJSON ::Redirect ::File ::Filehandle ::Stream)], [],
        q{no class has a send_body};
};

subtest q{a stream to a client that has gone: no production or synthetic response} => sub {
    my $connection = PAGI::Test::ConnectionState->new;
    $connection->_mark_disconnected(q{client_closed});
    my $ran = 0;
    my ($call, $sent) = recorded(PAGI::Response::Stream->new(body => async sub { $ran++ }), q{pagi.connection} => $connection);
    is [$call->is_done, $ran], [1, 0], q{the body never ran};
    is $sent, [], 'no synthetic start or end';
};

{
    package Local::Missing;    # a File that answers 404 with the file as the page, whatever the request asks
    use parent -norequire, q{PAGI::Response::File};
    sub start { my ($self, $head, $scope) = @_; $head->status(404); return $self->SUPER::start($head, $scope) }

    package Local::Digest;     # a File with an ETag of its own, added to the head for each request
    use parent -norequire, q{PAGI::Response::File};
    sub start { my ($self, $head, $scope) = @_; $head->add(q{etag}, q{"v7"}); return $self->SUPER::start($head, $scope) }

    package Local::Cached;     # a stream with trailers that answers a client that has it with a bare 304
    use parent -norequire, q{PAGI::Response::Stream};
    sub start {
        my ($self, $head, $scope) = @_;
        return $self->SUPER::start($head, $scope) unless grep { $_->[0] eq q{if-none-match} } @{ $scope->{headers} };
        $head->status(304);
        return undef;
    }
}

subtest q{the head decides: what a subclass sets before SUPER::start is what its parent goes by} => sub {
    my $whole = { type => q{http.response.body}, file => $path };
    for my $request ([q{range}, q{bytes=0-9}], [q{if-none-match}, q{*}], [q{if-modified-since}, q{Mon, 01 Jan 2035 00:00:00 GMT}]) {
        my (undef, $sent) = recorded(Local::Missing->new(path => $path), headers => [$request]);
        is [$sent->[0]{status}, $sent->[1]], [404, $whole], "File: a 404 set on the head stays a 404 with $request->[0], and the whole file goes";
        is [map { $_->[1] } grep { $_->[0] eq q{content-length} } @{ $sent->[0]{headers} }], [100], q{with its whole length};
    }
    my $digest = Local::Digest->new(path => $path);
    my (undef, $sent) = recorded($digest);
    is [map { $_->[1] } grep { $_->[0] eq q{etag} } @{ $sent->[0]{headers} }], [q{"v7"}], q{File: an ETag a subclass adds to the head is the only one sent};
    (undef, $sent) = recorded($digest, headers => [[q{if-none-match}, q{"v7"}]]);
    is $sent->[0]{status}, 304, q{If-None-Match is compared against it};
    (undef, $sent) = recorded($digest, headers => [[q{range}, q{bytes=0-9}], [q{if-range}, q{"v7"}]]);
    is $sent->[0]{status}, 206, q{and If-Range};
    (undef, $sent) = recorded($digest, headers => [[q{range}, q{bytes=0-9}], [q{if-range}, q{"other"}]]);
    is $sent->[0]{status}, 200, q{another: the whole file};

    my $cached = Local::Cached->new(has_trailers => 1, body => async sub {
        my ($writer) = @_;
        await $writer->write(q{a});
        $writer->set_trailers([[q{x-sum}, 1]]);
    });
    (undef, $sent) = recorded($cached, headers => [[q{if-none-match}, q{"x"}]]);
    is $sent, [{ type => q{http.response.start}, status => 304, headers => [] }, { type => q{http.response.body}, body => q{}, more => 0 }],
        q{Stream: a subclass that answers 304 from start sends a clean one, no trailers promised};
    (undef, $sent) = recorded($cached);
    is [$sent->[0]{trailers}, map { $_->{type} } @$sent], [1, qw(http.response.start http.response.body http.response.body http.response.trailers)],
        q{and its 200 still declares and sends its trailers};
    is $sent->[-1]{headers}, [[q{x-sum}, 1]], q{the ones set on the writer};
};

{
    package Local::Sized;     # a buffered class whose own headers repeat what the base derives
    use parent -norequire, q{PAGI::Response::Text};
    sub prepare_headers {
        my ($self, $args, %prepared) = @_;
        my $headers = $self->SUPER::prepare_headers($args, %prepared);
        PAGI::Utils::add_header_unless_present($headers, @$_) for [q{content-length}, 999], [q{content-type}, q{text/x-own}], [q{set-cookie}, q{own=1}], [q{x-own}, 1];
        return $headers;
    }

    package Local::Echo;      # reads the head as an author would, in scalar context
    use parent -norequire, q{PAGI::Response::Text};
    our @read;
    sub start {
        my ($self, $head, $scope) = @_;
        my $type = $head->header(q{content-type});
        my $none = $head->header(q{etag});
        @read = ($type, $none, $head->header_all(q{vary}), scalar $head->header(q{vary}));
        $head->add(q{x-saw}, $type);
        return $self->SUPER::start($head, $scope);
    }
}

subtest 'the head matches names in any case and replaces every occurrence' => sub {
    my $head = PAGI::Response::Head->new(status => 200, headers => [['etag', 'old']]);
    $head->set('ETag', 'new');
    is $head->header('ETAG'), 'new';
    is $head->header_all('etag'), ['new'];
    $head->add('Vary', 'Origin')->add('vary', 'Accept');
    is $head->header_all('VARY'), ['Origin', 'Accept'];
    $head->remove('VaRy');
    is $head->event->{headers}, [['etag', 'new']];
};

subtest q{headers for a subclass author: one value read plainly, and no field sent twice} => sub {
    my (undef, $sent) = recorded(Local::Echo->new(content => q{hi}, headers => [[Vary => q{a}], [Vary => q{b}]]));
    is \@Local::Echo::read, [q{text/plain; charset=utf-8}, undef, [q{a}, q{b}], q{a}],
        q{header: the first value, or undef, in scalar context; header_all: every value, in order};
    is [map { $_->[1] } grep { $_->[0] eq q{x-saw} } @{ $sent->[0]{headers} }], [q{text/plain; charset=utf-8}], q{and the value is usable as one};
    ok !PAGI::Response::Head->can(q{get}), q{one name for each: no get};

    is(Local::Sized->new(content => q{hi})->headers,
        [[q{content-length}, 2], [q{content-type}, q{text/plain; charset=utf-8}], [q{set-cookie}, q{own=1}], [q{x-own}, 1]],
        q{a class default fills only what is still missing: the derived length and type are the ones sent, once});
    is(Local::Sized->new(content => q{hi}, headers => [[q{Set-Cookie}, q{a=1}], [q{Set-Cookie}, q{b=2}], [q{X-Own}, q{mine}]])->headers,
        [[q{set-cookie}, q{a=1}], [q{set-cookie}, q{b=2}], [q{x-own}, q{mine}], [q{content-length}, 2], [q{content-type}, q{text/plain; charset=utf-8}]],
        q{a field you repeated is as you gave it, and yours win});
    is(Local::Sized->new(content => q{hi}, status => 204, content_type => undef)->headers,
        [[q{content-length}, 999], [q{content-type}, q{text/x-own}], [q{set-cookie}, q{own=1}], [q{x-own}, 1]],
        q{where the base derived none, the class supplies its own});
};

{
    package Local::Rows;    # a producer that pipes its own chunks; subclasses can add close
    sub new { my ($class, %args) = @_; return bless { calls => 0, closed => 0, %args }, $class }
    sub produce { my ($self, $writer) = @_; return $writer->pipe_from($self) }
    sub next_chunk {
        my ($self) = @_;
        $self->{calls}++;
        die "no cursor\n" if $self->{dies_at} && $self->{calls} == $self->{dies_at};
        my $row   = shift @{ $self->{rows} };
        my $chunk = defined $row ? Encode::encode(q{UTF-8}, join(q{,}, @$row) . "\r\n") : undef;
        return $self->{pending} = Future->new if $self->{gate} && $self->{calls} == $self->{gate};
        return Future->done($chunk);
    }

    package Local::Callable;    # a blessed code reference that is also a source
    my $asked = 0;
    sub new { return bless sub { die "called as code\n" }, shift }
    sub next_chunk { return Future->done($asked++ ? undef : q{from next_chunk}) }
}

subtest q{a prepared body writes chunks through the writer} => sub {
    my $rows = Local::Rows->new(rows => [[1, q{Zoë}], [2, q{Ada}]]);
    my $res = PAGI::Test::Client->new(app => PAGI::Response::Stream->new(
        body => $rows, content_type => q{text/csv; charset=utf-8}, filename => q{report.csv}))->get(q{/});
    is [$res->status, $res->content, $res->header(q{content-type}), $res->header(q{content-disposition}), $res->header(q{content-length})],
        [200, "1,Zo\xc3\xab\r\n2,Ada\r\n", q{text/csv; charset=utf-8}, q{attachment; filename="report.csv"}, undef],
        q{its chunks, typed and named, with no length};
    is $rows->{calls}, 3, q{asked until it gave undef, and not again};

    my ($call, $sent) = recorded(PAGI::Response::Stream->new(body => Local::Rows->new(rows => [[1], [2]])));
    is [map { $_->{body} // q{start} } @$sent], [q{start}, "1\r\n", "2\r\n", q{}], q{next_chunk returns Futures: each is waited for, and one of undef ends it};
    like dies { PAGI::Response::Stream->new(body => Local::Callable->new) }, qr/producer callback or an object with a produce method/,
        'a blessed coderef with only next_chunk is refused at construction';

    my $connection = PAGI::Test::ConnectionState->new;
    my $waiting = Local::Rows->new(rows => [[1], [2], [3]], gate => 2);
    ($call, $sent) = recorded(PAGI::Response::Stream->new(body => $waiting), q{pagi.connection} => $connection);
    is [map { $_->{body} // q{start} } @$sent], [q{start}, "1\r\n"], q{the start goes with the first chunk};
    $connection->_mark_disconnected(q{client_closed});
    ok !$waiting->{pending}->is_ready && !$call->is_ready, 'the in-flight read remains owned';
    $waiting->{pending}->done(2);
    is [$call->is_done, scalar @$sent, $waiting->{calls}], [1, 2, 2], q{nothing more is sent, and the source is not asked again};

    ($call, $sent) = recorded(PAGI::Response::Stream->new(body => Local::Rows->new(rows => [[1]], dies_at => 1)));
    is [$call->failure, scalar @$sent], ["no cursor\n", 0], q{a source that dies before its first chunk: call fails, and nothing was sent};
    ($call, $sent) = recorded(PAGI::Response::Stream->new(body => Local::Rows->new(rows => [[1], [2]], dies_at => 2)));
    is [$call->failure, map { $_->{type} } @$sent], ["no cursor\n", qw(http.response.start http.response.body)],
        q{one that dies later: what was sent stays sent, and no end goes};

    ($call, $sent) = recorded(PAGI::Response::Stream->new(body => Local::Rows->new(rows => [[1]]), has_trailers => 1));
    is $sent->[-1], { type => q{http.response.trailers}, headers => [] }, q{the producer sets no trailers: declared, they are an empty list};
};

{
    package Local::Closing;    # rows with a close, counted
    use parent -norequire, q{Local::Rows};
    sub close { my ($self, @given) = @_; $self->{closed}++; $self->{given} = [@given]; return $self->{close_future} // Future->done }
}

subtest q{close: a source that has one is closed once, however the stream ends} => sub {
    my $finished = Local::Closing->new(rows => [[1], [2]]);
    my ($call, $sent) = recorded(PAGI::Response::Stream->new(body => $finished));
    is [$call->is_done, $finished->{closed}, $sent->[-1]{more}], [1, 1, 0], q{finished: closed once, after the end was sent};

    my $connection = PAGI::Test::ConnectionState->new;
    my $left = Local::Closing->new(rows => [[1], [2], [3]], gate => 2);
    ($call) = recorded(PAGI::Response::Stream->new(body => $left), q{pagi.connection} => $connection);
    is $left->{closed}, 0, q{not while the stream runs};
    $connection->_mark_disconnected(q{client_closed});
    ok !$call->is_ready && !$left->{closed}, 'close waits for the borrowed read';
    $left->{pending}->done("late");
    is [$call->is_done, $left->{closed}], [1, 1], q{the client leaves: closed once, with rows still to give};

    my $early = Local::Closing->new(rows => [[1]], dies_at => 1);
    ($call) = recorded(PAGI::Response::Stream->new(body => $early));
    is [$call->failure, $early->{closed}], ["no cursor\n", 1], q{it dies before its first chunk: closed once, and call fails with its error};
    my $late = Local::Closing->new(rows => [[1], [2]], dies_at => 2);
    ($call) = recorded(PAGI::Response::Stream->new(body => $late));
    is [$call->failure, $late->{closed}], ["no cursor\n", 1], q{it dies later: closed once};

    my $gone = PAGI::Test::ConnectionState->new;
    $gone->_mark_disconnected(q{client_closed});
    my $never = Local::Closing->new(rows => [[1]]);
    ($call) = recorded(PAGI::Response::Stream->new(body => $never), q{pagi.connection} => $gone);
    is [$call->is_done, $never->{calls}, $never->{closed}], [1, 0, 1], q{the client had gone before the stream began: never asked, and still closed once};

    my $unread = Local::Closing->new(rows => [[1]], close_future => Future->new);
    ($call) = recorded(PAGI::Response::Stream->new(body => $unread), q{pagi.connection} => $gone);
    ok !$call->is_ready, 'already disconnected: waits for cleanup';
    is [$unread->{calls}, $unread->{closed}, $unread->{given}], [0, 1, ['disconnected']],
        'closes once without entering the producer';
    $unread->{close_future}->done;
    ok $call->is_done, 'the request finishes once the unread source closes';

    my $slow = Local::Closing->new(rows => [[1]], close_future => Future->new);
    ($call) = recorded(PAGI::Response::Stream->new(body => $slow));
    ok !$call->is_ready, q{a close that returns a Future is waited for};
    $slow->{close_future}->done;
    ok $call->is_done, q{and call is done once it is};

    my $plain = Local::Rows->new(rows => [[1]]);
    is warnings { ($call) = recorded(PAGI::Response::Stream->new(body => $plain)) }, [], q{a source with no close: nothing is called, nothing warned};
    ok $call->is_done && !$plain->{closed}, q{and the stream ends as any other};

    my $piped = Local::Closing->new(rows => [[1]]);
    my $closed_when_piped;
    ($call, $sent) = recorded(PAGI::Response::Stream->new(body => async sub {
        my ($writer) = @_;
        await $writer->write(q{head});
        await $writer->pipe_from($piped);
        $closed_when_piped = $piped->{closed};
    }));
    is $closed_when_piped, 0, q{pipe_from: not closed when its last chunk is written};
    is [$piped->{closed}, $piped->{given}], [0, undef], q{borrowed after the final send too};
};

{
    package Local::CloseProbe;
    use parent -norequire, q{Local::Closing};
    sub next_item { return Future->done(shift @{ $_[0]{rows} }) }
    sub can {
        my ($self, $method) = @_;
        $self->{close_lookups}++ if $method eq 'close';
        return $self->SUPER::can($method);
    }
}

subtest 'a prepared source has its cleanup selected at construction' => sub {
    my $source = Local::CloseProbe->new(rows => [1]);
    my $body = PAGI::Response::Stream::Producer->from_items($source);
    my $response = PAGI::Response::Stream->new(body => $body);
    my $lookups = $source->{close_lookups};
    ok $lookups, 'construction checks for cleanup';
    my ($call) = recorded($response);
    is [$call->is_done, $source->{close_lookups}, $source->{closed}, $source->{given}],
        [1, $lookups, 1, ['finished']], 'serving runs the prepared cleanup exactly once';
};

{
    package Local::ObservingWriter;
    use parent -norequire, 'PAGI::Response::Writer';
    our @seen;
    sub run_body {
        my ($self, $body) = @_;
        $self->connection->on_end(sub { push @seen, [@_]; return });
        return $self->SUPER::run_body($body);
    }

    package Local::ObservedStream;
    use parent -norequire, 'PAGI::Response::Stream';
    sub writer_class { 'Local::ObservingWriter' }
}

subtest 'a framework observes disconnect synchronously while producer cleanup is pending' => sub {
    local @Local::ObservingWriter::seen;
    my $gone = PAGI::Test::ConnectionState->new;
    $gone->_mark_disconnected('client_closed');
    my $cursor = Local::Closing->new(rows => [[1]], close_future => Future->new);
    my ($call) = recorded(Local::ObservedStream->new(body => $cursor), 'pagi.connection' => $gone);
    is [$cursor->{calls}, $cursor->{closed}, $cursor->{given}], [0, 1, ['disconnected']],
        'an unread producer still closes once';
    ok !$call->is_ready, 'the request waits for producer cleanup';
    is \@Local::ObservingWriter::seen, [['client_closed', undef]], 'the observer already received the terminal reason';
    $cursor->{close_future}->done;
    ok $call->is_done, 'the request completes';
    is scalar @Local::ObservingWriter::seen, 1, 'cleanup does not notify the observer again';

    my $open = PAGI::Test::ConnectionState->new;
    ($call) = recorded(Local::ObservedStream->new(body => Local::Rows->new(rows => [])), 'pagi.connection' => $open);
    ok $call->is_done, 'a producer without close finishes normally';
    $open->_mark_complete;
    is $Local::ObservingWriter::seen[1], [undef, undef], 'the same observer sees normal scope completion';
};

subtest q{close is told how the stream ended} => sub {
    my $finished = Local::Closing->new(rows => [[1]]);
    recorded(PAGI::Response::Stream->new(body => $finished));
    is $finished->{given}, [q{finished}], q{finished: the one argument};

    my $connection = PAGI::Test::ConnectionState->new;
    my $left = Local::Closing->new(rows => [[1], [2], [3]], gate => 2);
    my ($call) = recorded(PAGI::Response::Stream->new(body => $left), q{pagi.connection} => $connection);
    $connection->_mark_disconnected(q{client_closed});
    ok !$call->is_ready && !$left->{closed}, 'close waits for the borrowed read';
    $left->{pending}->done("late");
    is [$call->is_done, $left->{given}], [1, [q{disconnected}]], q{the client left: disconnected};

    my $early = Local::Closing->new(rows => [[1]], dies_at => 1);
    recorded(PAGI::Response::Stream->new(body => $early));
    my $late = Local::Closing->new(rows => [[1], [2]], dies_at => 2);
    recorded(PAGI::Response::Stream->new(body => $late));
    is [$early->{given}, $late->{given}], [[q{failed}], [q{failed}]], q{it died, before its first chunk or after: failed};

    my $gone = PAGI::Test::ConnectionState->new;
    $gone->_mark_disconnected(q{client_closed});
    my $never = Local::Closing->new(rows => [[1]]);
    recorded(PAGI::Response::Stream->new(body => $never), q{pagi.connection} => $gone);
    is $never->{given}, [q{disconnected}], q{the client had gone before the stream began: disconnected};

    my ($piped, $broken) = (Local::Closing->new(rows => [[1]]), Local::Closing->new(rows => [[1]]));
    recorded(PAGI::Response::Stream->new(body => async sub { await $_[0]->pipe_from($piped) }));
    recorded(PAGI::Response::Stream->new(body => async sub { await $_[0]->pipe_from($broken); die "after the source\n" }));
    is [$piped->{closed}, $broken->{closed}], [0, 0], 'borrowed on success and failure';
};

subtest q{body: a producer object or callback} => sub {
    my $at = qr/ at \Q${\ __FILE__}\E line/;
    my $message = qr/\Abody must be a producer callback or an object with a produce method$at/;
    like dies { PAGI::Response::Stream->new }, $message, q{neither: says both forms, at your line};
    like dies { PAGI::Response::Stream->new(body => q{abc}) }, $message, q{a string};
    like dies { PAGI::Response::Stream->new(body => [1]) }, $message, q{an array};
    like dies { PAGI::Response::Stream->new(body => bless {}, q{Local::NoChunks}) }, $message, q{an object with no produce};
    is get_content(PAGI::Response::Stream->new(body => async sub { await $_[0]->write(q{plain}) })), q{plain}, q{code is called with the writer};
    ok !PAGI::Response::Stream->can(q{produce}), q{produce belongs to the prepared body};
};

{
    package Local::OnRequest;    # a stream that promises trailers only to a client that asks for them
    use parent -norequire, q{PAGI::Response::Stream};
    sub start {
        my ($self, $head, $scope) = @_;
        $head->declare_trailers if grep { $_->[0] eq q{te} && $_->[1] eq q{trailers} } @{ $scope->{headers} };
        return $self->SUPER::start($head, $scope);
    }
}

subtest q{trailers are this request's: the writer ends by what the head declared} => sub {
    my $response = Local::OnRequest->new(body => async sub {
        my ($writer) = @_;
        await $writer->write(q{a});
        $writer->set_trailers([[q{x-sum}, 1]]);
    });
    ok !$response->has_trailers, q{the response declares none itself};
    my (undef, $sent) = recorded($response, headers => [[q{te}, q{trailers}]]);
    is [$sent->[0]{trailers}, $sent->[-1]], [1, { type => q{http.response.trailers}, headers => [[q{x-sum}, 1]] }],
        q{declared on the head for this request: promised in the start, and sent};
    (undef, $sent) = recorded($response);
    is [exists $sent->[0]{trailers}, $sent->[-1]{type}], [q{}, q{http.response.body}], q{not declared for the next: none promised, none sent};
};

{
    package Local::CSVRows;    # a stream subclass that accepts a row source
    use parent -norequire, q{PAGI::Response::Stream};
    use PAGI::Response::Stream::Producer ();
    sub default_content_type { q{text/csv; charset=utf-8} }
    sub format_item { my ($self, $row) = @_; return Encode::encode(q{UTF-8}, join($self->separator, @$row) . "\r\n") }
    sub separator { return q{,} }
    sub prepare_body {
        my ($self, $args) = @_;
        return $self->SUPER::prepare_body($args) unless exists $args->{rows};
        return PAGI::Response::Stream::Producer->from_items($args->{rows});
    }

    package Local::CSVSemicolon;    # a subclass of it that overrides what formats a row
    use parent -norequire, q{Local::CSVRows};
    sub format_item { my ($self, $row) = @_; return join(q{;}, @$row) . "\n" }

    package Local::Orders;     # a source of items: next_item gives a row, undef at the end; close is counted and told why
    sub new { my ($class, %args) = @_; return bless { closed => 0, calls => 0, %args }, $class }
    sub next_item { my ($self) = @_; $self->{calls}++; my $row = shift @{ $self->{rows} }; return Future->done($row) }
    sub close { my ($self, @given) = @_; $self->{closed}++; $self->{given} = [@given]; return Future->done }

    package Local::Both;       # an object that is a source of items and of chunks
    sub new { my ($class) = @_; return bless { items => [[q{an item}]], chunks => [q{a chunk}] }, $class }
    sub next_item  { return Future->done(shift @{ $_[0]{items} }) }
    sub next_chunk { return Future->done(shift @{ $_[0]{chunks} }) }
}

subtest q{a format prepares its own source argument as a stream body} => sub {
    my $orders = Local::Orders->new(rows => [[1, q{Zoë}], [2, q{Ada}]]);
    my $response = Local::CSVRows->new(rows => $orders, filename => q{orders.csv});
    can_ok $response->body, qw(produce close);
    is $orders->{calls}, 0, 'preparation leaves the cursor unread';
    my ($call, $sent) = recorded($response);
    is [map { $_->{body} // q{start} } @$sent], [q{start}, "1,Zo\xc3\xab\r\n", "2,Ada\r\n", q{}],
        q{each row the source gives goes through format_item and is written, then the end};
    is [$orders->{calls}, $orders->{closed}, $orders->{given}], [3, 1, [q{finished}]], q{asked until undef, and closed once, told it finished};
    is $response->headers, [[q{content-type}, q{text/csv; charset=utf-8}], [q{content-disposition}, q{attachment; filename="orders.csv"}]],
        q{typed and named as any response};
    Scalar::Util::weaken($response);
    undef $call;
    is $response, undef, q{the prepared callback allows the response to be freed};
    ($call, $sent) = recorded(Local::CSVRows->new(rows => Local::Orders->new(rows => [[7]])));
    is [map { $_->{body} // q{start} } @$sent], [q{start}, "7\r\n", q{}], q{its next_item returns Futures};

    is get_content(Local::CSVSemicolon->new(rows => Local::Orders->new(rows => [[1, q{a}]]))), "1;a\n",
        q{a subclass that overrides format_item changes what rows => a source sends};
    is get_content(Local::CSVSemicolon->new(body => async sub { await $_[0]->write_item([1, q{a}]) })), "1;a\n",
        q{and what write_item in a body sends, alike};

    is get_content(Local::CSVRows->new(body => async sub { await $_[0]->write_item([8, 9]) })), "8,9\r\n", q{body is still its parent's: code};
    is get_content(Local::CSVRows->new(body => Local::Rows->new(rows => [[5, 6]]))), "5,6\r\n", q{or a prepared producer that writes bytes};
    my $as_body = Local::CSVRows->new(body => async sub { await $_[0]->pipe_from(Local::Both->new) });
    is get_content($as_body), q{a chunk}, q{pipe_from reads chunks from a dual-protocol source};
    is get_content(Local::CSVRows->new(rows => Local::Both->new)), "an item\r\n", q{and given as rows, a source of items};

    my $at = qr/ at \Q${\ __FILE__}\E line/;
    is get_content(Local::CSVSemicolon->new(rows => [[1, q{a}]])), "1;a\n",
        q{array rows go through the same formatter as cursor rows};
    like dies { Local::CSVRows->new(rows => {}) }, qr/next_item method$at/,
        q{an invalid row source is refused when the response is built};
    like dies { Local::CSVRows->new(body => $orders) }, qr/\Abody must be a producer callback or an object with a produce method/,
        q{as body an object needs produce, as for Stream};
    like dies { Local::CSVRows->new }, qr/\Abody must be a producer callback or an object with a produce method/, q{neither: Stream's message};
    ok !PAGI::Response::Stream->can($_), "Stream has no $_: it knows one kind of source" for qw(source_methods prepare_source_argument);
};

{
    package Local::PreparedBody;
    sub next_chunk { die "body used the byte-source interface" }
    sub new { return bless { produced => 0, outcomes => [] }, shift }
    sub produce {
        my ($self, $writer) = @_;
        ++$self->{produced};
        return $writer->write('prepared');
    }
    sub close { my ($self, $outcome) = @_; push @{$self->{outcomes}}, $outcome; return $self->{closing} // Future->done }
}

subtest 'an application body owns its producer and asynchronous close' => sub {
    my $body = Local::PreparedBody->new;
    my $stream = PAGI::Response::Stream->new(body => $body);
    is $stream->body, exact_ref($body), 'a prepared body is used directly';
    is get_content($stream), 'prepared', 'its producer gets the request writer';
    is [$body->{produced}, $body->{outcomes}], [1, ['finished']], 'its own cleanup runs once';

    $body = Local::PreparedBody->new;
    $body->{closing} = Future->new;
    my $gone = PAGI::Test::ConnectionState->new;
    $gone->_mark_disconnected('client_closed');
    my ($call) = recorded(PAGI::Response::Stream->new(body => $body), 'pagi.connection' => $gone);
    is [$body->{produced}, $body->{outcomes}], [0, ['disconnected']], 'an unread body closes without producing';
    ok !$call->is_ready, 'still waiting for its close';
    $body->{closing}->done;
    ok $call->is_done, 'cleanup settled';
};

sub get_content { return PAGI::Test::Client->new(app => $_[0])->get(q{/})->content }

alarm 0;
done_testing;

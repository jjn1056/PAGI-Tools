package PAGI::Middleware::ConditionalGet;

use v5.24;
use warnings;
use parent 'PAGI::Middleware';
use Future::AsyncAwait;
use PAGI::Headers ();

my %keep = map { $_ => 1 } qw(cache-control content-location date etag expires last-modified vary);

async sub _send_304 {
    my ($send, $event) = @_;
    my @headers = grep { $keep{lc $_->[0]} } @{$event->{headers} // []};
    await $send->({type => 'http.response.start', status => 304, headers => \@headers});
    await $send->({type => 'http.response.body', body => '', more => 0});
}

sub call {
    my ($self, $scope, $receive, $send) = @_;
    my $app = $self->app;
    return $app->($scope, $receive, $send)
        unless $scope->{type} eq 'http' && $scope->{method} =~ /\A(?:GET|HEAD)\z/;

    my $request = PAGI::Headers->new($scope->{headers});
    return $app->($scope, $receive, $send)
        unless @{$request->get_all('if-none-match')} || defined $request->get_single('if-modified-since');

    my $replacement;
    my $wrapped = sub {
        my ($event) = @_;
        # The original body and trailers belong to the 200. If the 304
        # is still in flight, their sends wait for it too.
        return $replacement if $replacement;
        return $send->($event) unless $event->{type} eq 'http.response.start';
        my $status = $event->{status};
        return $send->($event) if $status < 200 || $status >= 300 || $status == 204 || $status == 205;
        my $headers = PAGI::Headers->new($event->{headers});
        return $send->($event) unless $request->not_modified(
            etag          => $headers->get_single('etag'),
            last_modified => $headers->get_single('last-modified'),
        );
        return $replacement = _send_304($send, $event);
    };
    return $app->($scope, $receive, $wrapped);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::Middleware::ConditionalGet - Answer a matching GET or HEAD with 304 Not Modified

=head1 SYNOPSIS

    use v5.40;
    use PAGI::Middleware::ConditionalGet;
    use PAGI::Response::Text;

    my $menu = PAGI::Response::Text->new(
        content => "Today's soup is tomato.\n",
        headers => [etag => '"menu-7"', 'cache-control' => 'no-cache'],
    );

    my $app = PAGI::Middleware::ConditionalGet->new->wrap($menu);

=head1 DESCRIPTION

If your application already sends an ETag or Last-Modified, wrap it in
ConditionalGet to save sending the same body twice. The client keeps
the cached copy. Your application supplies the current tag or date.

The application still runs on every request that reaches it. ConditionalGet
wraps C<$send> and makes its decision when it sees C<http.response.start>.
By then the application may have queried the database and rendered the
whole page. Even a streaming producer can keep generating chunks that
the middleware discards. ConditionalGet never buffers the body.

To avoid that work when you already know the current revision, see
L</Skip the database query>.

Only HTTP GET and HEAD responses with a 2xx status other than 204 or 205
are eligible. L<PAGI::Response::File> already handles conditional requests
before it selects a byte range.

=head1 CONDITIONS

C<If-None-Match> takes precedence over C<If-Modified-Since>. Any tag
in the list can match, ignoring a leading C<W/> on either tag. A lone
C<*> matches even when the response has no ETag. A malformed list sends
the original response, even if the date would have matched.

Without C<If-None-Match>, a single valid C<If-Modified-Since> matches
if the response's C<Last-Modified> is no later than that date.

The 304 keeps Cache-Control, Content-Location, Date, ETag, Expires,
Last-Modified and Vary. The original body and trailers are discarded.

=head1 COOKBOOK

=head2 Watch the browser check its copy

Run F<examples/middleware/conditional-get.pl>. Here are the three
exchanges from that example, with unrelated headers omitted.

The first time the browser asks for the menu, it gets all 24 bytes
and a tag identifying this version.

    GET / HTTP/1.1
    Host: localhost:5000

    HTTP/1.1 200 OK
    ETag: "menu-7"
    Cache-Control: no-cache
    Content-Type: text/plain; charset=utf-8
    Content-Length: 24

    Today's soup is tomato.

C<no-cache> allows the browser to store the menu but requires it to
check before reusing it. On the next visit the browser sends the tag
back. It wants the body only if the current tag differs.

    GET / HTTP/1.1
    Host: localhost:5000
    If-None-Match: "menu-7"

    HTTP/1.1 304 Not Modified
    ETag: "menu-7"
    Cache-Control: no-cache

That's the entire reply. The application offered a 200 with the same
ETag, so the middleware sent a 304 and discarded the 24 bytes. The
browser displays the copy it saved on the first visit.

Another browser still has yesterday's menu. Its tag differs, so the
middleware passes the application's 200 through unchanged.

    GET / HTTP/1.1
    Host: localhost:5000
    If-None-Match: "menu-6"

    HTTP/1.1 200 OK
    ETag: "menu-7"
    Cache-Control: no-cache
    Content-Type: text/plain; charset=utf-8
    Content-Length: 24

    Today's soup is tomato.

=head2 Skip the database query

Suppose the shop publishes a numbered menu. Each worker already knows
which revision to serve. A query loads the soup for that revision.
Check the tag I<before> running the query with
L<PAGI::Request/not_modified>. This endpoint works on its own.

    use v5.40;

    package Menu {
        use parent 'PAGI::App::Endpoint::HTTP';
        use Class::Tiny qw(revision load_soup);
        use Future::AsyncAwait;
        use PAGI::Response;
        use PAGI::Response::Text;

        async sub get ($self, $req) {
            my $revision = $self->revision;
            my $etag = qq{"menu-$revision"};
            my $headers = [etag => $etag, 'cache-control' => 'no-cache'];

            return PAGI::Response->new(status => 304, headers => $headers)
                if $req->not_modified(etag => $etag);

            my $soup = await $self->load_soup->($revision);
            return PAGI::Response::Text->new(
                headers => $headers, content => "Today's soup is $soup.\n",
            );
        }
    }

    sub menu_app ($db, $published_revision) {
        return Menu->new(
            revision  => $published_revision,
            load_soup => sub ($revision) { $db->soup_for_revision($revision) },
        );
    }

Here C<soup_for_revision> is your application's query and returns a
Future. Both replies carry the same ETag and cache policy. Run
F<examples/request/conditional-get.pl> for a version with an in-memory
table. Try the three requests above. Only the first and third print
C<Loading menu 7> on the server.

Check access and establish that the requested menu exists before
returning a 304. The tag must change whenever the response bytes change,
including when you edit the template. Keep the published revision
current across workers and load that exact revision on a miss.

If finding the current revision takes a query, you still pay for that
query. You can save the larger query and the rendering. If the only
way to get a tag is to hash the finished page, the middleware can still
save the transfer.

=head2 Let the browser skip the request

Even a 304 takes a round trip. If the shop can live with a menu up to
a minute out of date, replace C<no-cache> on both replies with
C<max-age=60>. The browser can reuse a fresh copy without contacting
the server. Once it expires, the ETag lets the browser check again.

=head2 Keep Vary, CORS and security headers on a 304

    use v5.40;
    use PAGI::Utils qw(with_middleware);
    use PAGI::Middleware::SecurityHeaders;
    use PAGI::Middleware::CORS;
    use PAGI::Middleware::ConditionalGet;
    use PAGI::Middleware::GZip;

    my $app = with_middleware($report,
        PAGI::Middleware::SecurityHeaders->new,
        PAGI::Middleware::CORS->new(origins => ['https://app.example.com']),
        PAGI::Middleware::ConditionalGet->new,
        PAGI::Middleware::GZip->new,
    );

The response travels up the list. For a report with a weak ETag such as
C<W/"report-7">, GZip can compress the report and add C<Accept-Encoding>
to Vary. ConditionalGet carries Vary into the 304. CORS adds Origin to
Vary and SecurityHeaders applies its defaults on either status.

Put middleware that sets other headers you need on a 304 outside
ConditionalGet too, including middleware that sets cookies.

=head1 SEE ALSO

L<PAGI::Middleware>, L<PAGI::Response::File>, L<PAGI::Headers/not_modified>,
L<RFC 9110, section 15.4.5|https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4.5>,
L<RFC 9111, section 5.2.2|https://www.rfc-editor.org/rfc/rfc9111.html#section-5.2.2>

=cut

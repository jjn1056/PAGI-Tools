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
        return $send->($event) unless $request->_not_modified(
            $headers->get_single('etag'), $headers->get_single('last-modified'),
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

The first GET returns the menu and its ETag. When the client asks again
with C<If-None-Match: "menu-7">, it can reuse the copy it has. The
middleware sends a 304 with no body. Change the tag when the menu changes.

Your app still runs. ConditionalGet decides when it sees the response
headers, without reading or buffering the body. It saves sending the
body to the client. If preparing the menu is expensive, the application
can check its revision before doing that work.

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

L<PAGI::Middleware>, L<PAGI::Response::File>,
L<RFC 9110, section 15.4.5|https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4.5>

=cut

package PAGI::Response::HTML;

use v5.24;
use warnings;
use parent 'PAGI::Response::Text';

sub default_content_type { return 'text/html; charset=' . $_[0]->charset }

1;

=encoding UTF-8

=head1 NAME

PAGI::Response::HTML - an HTML response with a selectable character encoding

=head1 SYNOPSIS

    use v5.40;
    use utf8;
    use Future::AsyncAwait;
    use PAGI::Response::HTML;

    my $app = async sub ($scope, $receive, $send) {
        die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
        my $response = PAGI::Response::HTML->new(content => "<p>Hello, 🌍!</p>\n");
        await $response->call($scope, $receive, $send);
    };

    $app;

=head1 DESCRIPTION

A L<PAGI::Response::Text> for HTML markup. The default is UTF-8 with
C<Content-Type: text/html; charset=utf-8>. Pass C<charset> to C<new> to
select the encoding for a page and name it in the generated header.

HTML sends the markup you give it as it is. It doesn't escape or sanitize
anything, so a value from a request that goes into the markup is yours to
escape, or build the page with a template engine that does.

=head1 METHODS

=head2 default_content_type

    my $type = $response->default_content_type;   # 'text/html; charset=utf-8'

=head1 COOKBOOK

=head2 Serve a page in Windows-1252

If a client expects Windows-1252, override C<default_charset> in an HTML subclass
and pass the markup to C<new> as Perl characters:

    use v5.40;
    use utf8;

    package WindowsHTML {
        use parent 'PAGI::Response::HTML';
        sub default_charset { 'windows-1252' }
    }

    my $response = WindowsHTML->new(content => '<p>Tickets cost €20.</p>');

The response sends C<Content-Type: text/html; charset=windows-1252> and
encodes the euro sign as the single byte C<0x80>. If the markup contains
a character Windows-1252 cannot represent, C<new> raises an error.

=head2 Serve a single Windows-1252 page without a subclass

Pass the markup as characters and select its encoding on the response:

    use utf8;
    use PAGI::Response::HTML;

    my $response = PAGI::Response::HTML->new(
        content => '<p>Tickets cost €20.</p>',
        charset => 'windows-1252',
    );

This produces the same Windows-1252 body and Content-Type as the subclass
above.

=head1 SEE ALSO

L<PAGI::Response::Text>, L<PAGI::Response>

=cut

package PAGI::Response::Text;

use v5.24;
use warnings;
use parent 'PAGI::Response';
use Encode ();
use PAGI::Utils ();

sub prepare {
    my ($self, $args) = @_;
    $self->{charset} = $args->{charset} // $self->default_charset;
    return $self->SUPER::prepare($args);
}

# The body: the content made into text, then encoded in the class's charset.
sub prepare_body {
    my ($self, $args) = @_;
    return $self->encode_text($self->as_text($args->{content}));
}

# The content as characters: no content is empty, and an object that
# stringifies is its string. Any other reference isn't text.
sub as_text {
    my ($self, $content) = @_;
    return PAGI::Utils::stringified($content, 'content') // '';
}

# Encode in the charset named in the generated Content-Type.
sub encode_text {
    my ($self, $text) = @_;
    return Encode::encode($self->charset, $text, Encode::FB_CROAK);
}

# The type: a text/* type that names no charset
# gets one, as Starlette's does. Any other type, or none, is as given. A
# Content-Type you put in headers is yours, and sent untouched.
sub prepare_content_type {
    my ($self, $args, %prepared) = @_;
    my $type = $self->SUPER::prepare_content_type($args, %prepared);
    return $type unless defined $type && $type =~ m{\Atext/} && $type !~ /charset=/i;
    return "$type; charset=" . $self->charset;
}

# The default type is plain text in the charset used for the body.
sub default_content_type { return 'text/plain; charset=' . $_[0]->charset }

sub charset {
    my ($self) = @_;
    return ref($self) ? $self->{charset} : $self->default_charset;
}

sub default_charset { return 'utf-8' }

1;

=encoding UTF-8

=head1 NAME

PAGI::Response::Text - a text response with a selectable character encoding

=head1 SYNOPSIS

An application that answers with text:

    use v5.40;
    use utf8;   # the characters in this file are characters, not bytes
    use Future::AsyncAwait;
    use PAGI::Response::Text;

    my $app = async sub ($scope, $receive, $send) {
        die "unsupported scope type: $scope->{type}\n" unless $scope->{type} eq 'http';
        my $response = PAGI::Response::Text->new(content => "Hello, 🌍\n");
        await $response->call($scope, $receive, $send);
    };

    $app;

A response is itself an application, so one that's the same for everyone
can be the whole file:

    use v5.40;
    use utf8;
    use PAGI::Response::Text;

    PAGI::Response::Text->new(content => "Hello, 🌍\n");

Serve either with C<pagi-server --app hello.pl>.

=head1 DESCRIPTION

A L<PAGI::Response> whose content is characters. The default encoding is UTF-8.
The body is encoded when you build the response, and its type is
C<text/plain; charset=utf-8> unless you give one. Everything else, from the
status and headers to C<call>, is L<PAGI::Response>'s.

=head1 CONSTRUCTOR ARGUMENTS

As L<PAGI::Response>'s, with these differences.

=over 4

=item content

Characters, encoded in the selected charset when you build the response; C<undef>, or none,
is an empty body. An object that overloads stringification is its string.
Any other reference dies at C<new>, as does a character the selected
encoding cannot represent.

Give characters, not bytes you've encoded already: those would be encoded a
second time. For bytes, use L<PAGI::Response>.

=item charset

The encoding for this response. C<Encode> uses it to turn characters into
body bytes. It defaults to the class's C<default_charset>, normally C<utf-8>.

=item content_type

A C<text/*> type with no charset gets the selected charset appended.
For example, with the defaults, C<text/csv> becomes
C<text/csv; charset=utf-8>. Any other type (C<application/xml>, say) is
sent as given, and so is C<undef>, which sends none. A Content-Type you put
in C<headers> is yours, and sent untouched.

C<charset> selects the body's encoding. An explicit charset in Content-Type
sets the label only. For text in another encoding, see L</"Another charset">.

=back

=head1 METHODS

=head2 prepare_body

    my $body = $response->prepare_body($args);

Calls C<as_text> to obtain characters, then C<encode_text> to produce the
body bytes. Override C<as_text> to format application data and inherit the
charset handling. Override C<encode_text> when you need a different policy
for turning those characters into bytes.

=head2 as_text

    my $text = $response->as_text($content);

The content as characters: C<undef> is empty, and an object that overloads
stringification is its string. Any other reference dies. A format whose
content isn't a string overrides this to make the text; see
L</A text format of your own>.

=head2 encode_text

    my $bytes = $response->encode_text($text);

Encodes the characters with L<Encode> using C<charset>. A character the
encoding cannot represent raises an error when the response is built.
Override this method for a different error policy, such as substituting
a replacement character.

=head2 prepare_content_type

The type you gave, else the class's, with the charset added to a C<text/*>
type as described under L</content_type>.

=head2 default_content_type

    my $type = $response->default_content_type;   # 'text/plain; charset=utf-8'

C<text/plain>, with the class's C<charset>.

=head2 charset

    my $charset = $response->charset;   # 'utf-8'

The charset C<encode_text> encodes to: named in the default type, and
added to a C<text/*> type you give without one.

=head2 default_charset

Returns C<utf-8>. A subclass can override this to supply the default used
when the caller omits C<charset>.

=head1 SUBCLASSING

=head2 A text format of your own

Text is the base for any format whose content is text: subclass it and set
C<default_content_type>, and the encoding and the charset are done for you.
To take something other than a string, override C<as_text> to make the
text. Here L<Text::CSV> quotes the fields and terminates each record.
Text encodes the result as UTF-8:

    package CSV {
        use v5.40;
        use parent 'PAGI::Response::Text';
        use Text::CSV ();

        sub default_content_type { 'text/csv' }   # sent as text/csv; charset=utf-8

        sub as_text ($self, $rows) {
            my $csv = Text::CSV->new({ binary => 1, auto_diag => 2, eol => "\r\n" });
            my $text = '';
            for my $row (@$rows) {
                $csv->combine(@$row);
                $text .= $csv->string;
            }
            return $text;
        }
    }

    my $report = CSV->new(content => [['id', 'name'], [1, 'Lovelace, Ada']]);
    # The second CSV record is 1,"Lovelace, Ada"

=head1 COOKBOOK

=head2 Another charset

=head3 Send one plain-text response in Latin-1

Pass the text as Perl characters and set C<charset> on the response.

    use utf8;
    use PAGI::Response::Text;

    my $response = PAGI::Response::Text->new(
        content => "Café closed for the day.\n",
        charset => 'iso-8859-1',
    );

The response sends C<Content-Type: text/plain; charset=iso-8859-1> and
encodes the C<é> as the single byte C<0xE9>.

=head3 Use Latin-1 by default in a subclass

If you regularly send text to a client that expects Latin-1, override
C<default_charset> so callers can omit C<charset>.

    use utf8;

    package Latin1 {
        use parent 'PAGI::Response::Text';
        sub default_charset { 'iso-8859-1' }
    }

    my $response = Latin1->new(content => "Café closed for the day.\n");

This produces the same body and Content-Type as the first example.
Callers can still pass C<charset> to select another encoding for one response.

=head1 SEE ALSO

L<PAGI::Response>, L<PAGI::Response::JSON>

=cut

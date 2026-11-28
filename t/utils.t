use v5.24;
use warnings;
use Test2::V0;

use PAGI::Utils;

package Local::Name {
    use overload '""' => sub { 'Ada' }, fallback => 1;
    sub new { bless {}, shift }
}

subtest 'as_string: strings, numbers and objects that stringify' => sub {
    is PAGI::Utils::as_string('hello', 'name'), 'hello', 'a string';
    is PAGI::Utils::as_string(42, 'name'), '42', 'a number, as a string';
    is PAGI::Utils::as_string(Local::Name->new, 'name'), 'Ada', 'an object that stringifies: its string';
    ok !ref PAGI::Utils::as_string(Local::Name->new, 'name'), 'a plain string, not the object';
    is PAGI::Utils::as_string(undef, 'name'), undef, 'undef stays undef';
};

subtest 'as_string: any other reference dies, naming the argument' => sub {
    for my $value ([], {}, sub { 1 }, \'x', bless({}, 'Local::Plain')) {
        like dies { PAGI::Utils::as_string($value, 'filename') },
            qr/\Afilename must be a string, or an object that stringifies at \Q${\ __FILE__}\E line/,
            ref $value;
    }
};

subtest 'content_disposition: the header value, RFC 6266' => sub {
    is PAGI::Utils::content_disposition('inline', undef), 'inline', 'no filename: the disposition alone';
    is PAGI::Utils::content_disposition('attachment', 'report.pdf'), 'attachment; filename="report.pdf"',
        'a printable ASCII filename, quoted';
    is PAGI::Utils::content_disposition('attachment', 'a "b" \c.txt'), 'attachment; filename="a \"b\" \\\\c.txt"',
        'quotes and backslashes escaped';
    is PAGI::Utils::content_disposition('attachment', "r\x{e9}sum\x{e9}.pdf"),
        q{attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf}, 'any other: UTF-8, percent-encoded (RFC 8187)';
};

subtest 'media_type_for: the type a name\'s extension names' => sub {
    is PAGI::Utils::media_type_for('report.pdf'), 'application/pdf', 'an extension it knows';
    is PAGI::Utils::media_type_for('REPORT.PDF'), 'application/pdf', 'in any case';
    is PAGI::Utils::media_type_for('backup.tar.gz'), 'application/gzip', 'the last extension';
    is PAGI::Utils::media_type_for('/srv/site/logo.png'), 'image/png', 'a path';
    is PAGI::Utils::media_type_for('notes.xyz'), undef, 'one it does not know: undef';
    is PAGI::Utils::media_type_for('README'), undef, 'no extension';
    is PAGI::Utils::media_type_for('/srv/conf.d/README'), undef, 'a dot in a directory is not an extension';
    is PAGI::Utils::media_type_for(undef), undef, 'no name';
};

done_testing;

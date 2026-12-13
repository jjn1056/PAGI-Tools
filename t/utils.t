use v5.24;
use warnings;
use Test2::V0;

use File::Spec;
use PAGI::Utils qw(app_home);

subtest 'app_home resolves the application directory at call time' => sub {
    local $ENV{PAGI_HOME};
    delete $ENV{PAGI_HOME};
    my $entry = File::Spec->catfile('demo', 'app.pl');
    is app_home(), File::Spec->rel2abs('.'), 'defaults to the working directory';
    is app_home($entry), File::Spec->rel2abs('demo'), 'entry file supplies its directory';
    $ENV{PAGI_HOME} = '';
    is app_home($entry), File::Spec->rel2abs('demo'), 'empty override is ignored';
    $ENV{PAGI_HOME} = 'deployment';
    is app_home($entry), File::Spec->rel2abs('deployment'), 'relative override wins';
    $ENV{PAGI_HOME} = File::Spec->rel2abs('elsewhere');
    is PAGI::Utils::app_home(), $ENV{PAGI_HOME}, 'absolute override works without an entry file';
};

package Local::Name {
    use overload '""' => sub { 'Ada' }, fallback => 1;
    sub new { bless {}, shift }
}

subtest 'string values distinguish structured data from text' => sub {
    is PAGI::Utils::_string_value({}), undef;
    is PAGI::Utils::_string_value(Local::Name->new), 'Ada';
    is PAGI::Utils::_string_value(''), '';
    is PAGI::Utils::_string_value('0'), '0';
};

subtest 'stringified: strings, numbers and objects that stringify' => sub {
    is PAGI::Utils::stringified('hello', 'name'), 'hello', 'a string';
    is PAGI::Utils::stringified(42, 'name'), '42', 'a number, as a string';
    is PAGI::Utils::stringified(Local::Name->new, 'name'), 'Ada', 'an object that stringifies: its string';
    ok !ref PAGI::Utils::stringified(Local::Name->new, 'name'), 'a plain string, not the object';
    is PAGI::Utils::stringified(undef, 'name'), undef, 'undef stays undef';
};

subtest 'stringified: any other reference dies, naming the argument' => sub {
    for my $value ([], {}, sub { 1 }, \'x', bless({}, 'Local::Plain')) {
        like dies { PAGI::Utils::stringified($value, 'path') },
            qr/\Apath must be a string, or an object that stringifies at \Q${\ __FILE__}\E line/,
            ref $value;
    }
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

subtest q{add_header_unless_present: one more header, where there is none of its name} => sub {
    my $headers = [[q{content-type}, q{text/plain}], [q{Set-Cookie}, q{a=1}], [q{set-cookie}, q{b=2}]];
    is [PAGI::Utils::add_header_unless_present($headers, q{x-id} => 7)], [], q{returns nothing};
    is $headers->[-1], [q{x-id}, 7], q{absent: appended, as given};
    my @before = map { [@$_] } @$headers;
    PAGI::Utils::add_header_unless_present($headers, q{content-type} => q{text/html});
    PAGI::Utils::add_header_unless_present($headers, q{Content-Type} => q{text/html});
    PAGI::Utils::add_header_unless_present($headers, q{SET-COOKIE} => q{c=3});
    PAGI::Utils::add_header_unless_present($headers, q{X-ID} => 8);
    is $headers, \@before, q{present, in any case of letters: the list is untouched, a repeated field included};
    PAGI::Utils::add_header_unless_present($headers, q{Location} => q{/there});
    is $headers->[-1], [q{Location}, q{/there}], q{the name is added as you wrote it};
    my $empty = [];
    PAGI::Utils::add_header_unless_present($empty, etag => q{"x"});
    is $empty, [[q{etag}, q{"x"}]], q{onto an empty list};
};

done_testing;

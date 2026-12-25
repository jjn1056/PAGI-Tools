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
    is app_home($entry, 'assets'), File::Spec->rel2abs(File::Spec->catdir('demo', 'assets')),
        'a directory beside the entry file';
    is app_home($entry, 'assets', 'index.html'),
        File::Spec->rel2abs(File::Spec->catfile('demo', 'assets', 'index.html')),
        'a nested file need not exist';
    is app_home(undef, 'index.html'), File::Spec->rel2abs('index.html'),
        'undef uses the working directory for a child path';
    $ENV{PAGI_HOME} = '';
    is app_home($entry), File::Spec->rel2abs('demo'), 'empty override is ignored';
    $ENV{PAGI_HOME} = 'deployment';
    is app_home($entry), File::Spec->rel2abs('deployment'), 'relative override wins';
    is app_home($entry, 'index.html'), File::Spec->rel2abs(File::Spec->catfile('deployment', 'index.html')),
        'relative override replaces only the base';
    $ENV{PAGI_HOME} = File::Spec->rel2abs('elsewhere');
    is PAGI::Utils::app_home(), $ENV{PAGI_HOME}, 'absolute override works without an entry file';
    is app_home($entry, 'assets', 'site.css'), File::Spec->catfile($ENV{PAGI_HOME}, 'assets', 'site.css'),
        'absolute override keeps all path components';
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

subtest 'merge_vary keeps the first spelling and leaves unrelated pairs alone' => sub {
    my $headers = [['set-cookie', 'a=1'], ['Vary', 'Origin, Accept'], ['set-cookie', 'b=2'],
                   ['vary', "accept,  accept-encoding\t"]];
    PAGI::Utils::merge_vary($headers, 'Accept-Encoding');
    is $headers, [['set-cookie', 'a=1'], ['set-cookie', 'b=2'],
                  ['vary', 'Origin, Accept, accept-encoding']];
    PAGI::Utils::merge_vary($headers, 'X-Locale');
    is $headers->[-1], ['vary', 'Origin, Accept, accept-encoding, X-Locale'];
    push @$headers, ['Vary', '*'];
    PAGI::Utils::merge_vary($headers, 'Origin');
    is $headers->[-1], ['vary', '*'];
};

done_testing;

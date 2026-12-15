use v5.24;
use warnings;
use Test2::V0;
use Cwd qw(getcwd);
use Future;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use PAGI::App::File;
use PAGI::App::URLMap;
use PAGI::Test::Client;

my $dir = tempdir(CLEANUP => 1);
my $root = "$dir/public";
make_path("$root/docs", "$root/empty", "$root/.drafts");
sub write_file {
    my ($path, $content) = @_;
    open my $fh, '>:raw', $path or die "$path: $!";
    print {$fh} $content;
    close $fh or die "$path: $!";
}
write_file("$root/site.css", 'body {}');
write_file("$root/index.html", 'home');
write_file("$root/index.htm", 'second index');
write_file("$root/docs/index.htm", 'nested index');
write_file("$root/.drafts/note.txt", 'draft');
write_file("$root/.index", 'hidden index');
write_file("$root/caf\xc3\xa9.txt", 'UTF-8 filename');
write_file("$root/100%25.txt", 'literal percent escape');

sub mounted {
    my $map = PAGI::App::URLMap->new;
    $map->mount('/assets' => PAGI::App::File->new(root => $root, @_));
    return PAGI::Test::Client->new(app => $map);
}

my $client = mounted();
my $get = $client->get('/assets/site.css');
is [$get->status, $get->content, $get->header('content-type')], [200, 'body {}', 'text/css'];
my $head = $client->head('/assets/site.css');
is [$head->status, $head->content, $head->header('content-length')], [200, '', 7];
is $client->get('/assets/site.css', headers => {'if-none-match' => $get->header('etag')})->status, 304;
my $range = $client->get('/assets/site.css', headers => {range => 'bytes=0-3'});
is [$range->status, $range->content, $range->header('content-range')], [206, 'body', 'bytes 0-3/7'];
is $client->get('/assets/site.css', headers => {range => 'bytes=12-'})->status, 416;
my $mount = $client->get('/assets?lang=en');
is [$mount->status, $mount->header('location')], [308, '/assets/?lang=en'];
is $client->get($mount->header('location'))->content, 'home';
my $docs = $client->head('/assets/%64ocs?tag=a%2Fb&tag=c');
is [$docs->status, $docs->header('location'), $docs->content],
    [308, '/assets/%64ocs/?tag=a%2Fb&tag=c', ''];
is $client->get('/assets/docs/')->content, 'nested index';
is $client->get('/assets/empty')->status, 404, 'no redirect without an index';
is $client->get('/assets/missing')->status, 404;
is $client->get('/assets/site.css/')->status, 404;
is $client->get('/assets/site.css/.')->status, 404;
is mounted(index => ['site.css/'])->get('/assets')->status, 404;
is $client->head('/assets/missing')->content, '';
my $method = $client->post('/assets/missing');
is [$method->status, $method->header('allow')], [405, 'GET, HEAD'];
is $client->get('/assets/caf%C3%A9.txt')->content, 'UTF-8 filename';
is $client->get('/assets/100%2525.txt')->content, 'literal percent escape', 'no second URL decode';
is $client->get('/assets/.drafts/note.txt')->status, 403;
is mounted(allow_hidden => 1)->get('/assets/.drafts/note.txt')->content, 'draft';
is mounted(index => ['.index', 'index.htm'])->get('/assets/')->content, 'second index';
is mounted(allow_hidden => 1, index => ['.index'])->get('/assets/')->content, 'hidden index';
is mounted(index => [])->get('/assets')->status, 404;

subtest 'subclass default index' => sub {
    package Local::Files {
        use parent 'PAGI::App::File';
        sub default_index { ['index.htm', 'index.html'] }
    }
    my $app = Local::Files->new(root => $root);
    is(PAGI::Test::Client->new(app => $app)->get('/')->content, 'second index', 'uses subclass order');
    my $disabled = Local::Files->new(root => $root, index => []);
    is(PAGI::Test::Client->new(app => $disabled)->get('/')->status, 404, 'explicit empty list wins');
};

subtest 'file_response gets the selected file' => sub {
    package Local::NamedFiles {
        use parent 'PAGI::App::File';
        use File::Basename qw(basename);
        sub file_response {
            my ($self, $path) = @_;
            return PAGI::Response::File->new(path => $path,
                headers => [['x-file', basename($path)]]);
        }
    }
    my $files = PAGI::Test::Client->new(app => Local::NamedFiles->new(root => $root));
    is $files->get('/site.css')->header('x-file'), 'site.css';
    is $files->get('/docs/')->header('x-file'), 'index.htm';
    is $files->get('/docs')->status, 308;
};

# Supply decoded scope paths as a server would. No user agent normalization.
my $files = PAGI::App::File->new(root => $root, allow_hidden => 1);
{
    my @wire;
    $files->call({type => 'http', method => 'GET', path => '/docs', root_path => '/files',
        query_string => 'q=x%20y'}, sub { die 'unexpected read' },
        sub { push @wire, $_[0]; Future->done })->get;
    my %headers = map { @$_ } @{$wire[0]{headers}};
    is $headers{location}, '/files/docs/?q=x%20y', 'rebuild the public URL when raw_path is absent';
}
for my $path ('/../site.css', '/a\\..\\site.css', "/bad\0name", '/.../x') {
    my @wire;
    $files->call({type => 'http', method => 'GET', path => $path}, sub { die 'unexpected read' },
        sub { push @wire, $_[0]; Future->done })->get;
    is $wire[0]{status}, 403, 'unsafe components remain forbidden with allow_hidden';
}
like dies { $files->call({type => 'sse'}, sub { die }, sub { die })->get },
    qr/http scope/, 'does not answer another protocol with a file';
subtest 'default public root' => sub {
    my $cwd = getcwd();
    chdir $dir or die $!;
    local $ENV{PAGI_HOME} = $root;
    local $ENV{PAGI_APP_FILE_ROOT} = 'public';
    my $map = PAGI::App::URLMap->new;
    $map->mount('/assets' => PAGI::App::File->new);
    my $explicit = PAGI::App::File->new(root => '.');
    $ENV{PAGI_APP_FILE_ROOT} = '';
    my $empty = PAGI::App::File->new;
    delete $ENV{PAGI_APP_FILE_ROOT};
    my $unset = PAGI::App::File->new;
    chdir $cwd or die $!;

    is(PAGI::Test::Client->new(app => $map)->get('/assets/site.css')->content,
        'body {}', 'mounted app keeps the relative environment root selected at construction');
    for my $case ([$explicit, 'explicit root wins'], [$empty, 'empty uses cwd'], [$unset, 'unset uses cwd']) {
        my ($app, $label) = @$case;
        is(PAGI::Test::Client->new(app => $app)->get('/public/site.css')->content, 'body {}', $label);
    }
};
{
    my $cwd = getcwd();
    chdir $dir or die $!;
    my $relative = PAGI::App::File->new(root => 'public');
    chdir $cwd or die $!;
    is(PAGI::Test::Client->new(app => $relative)->get('/site.css')->content, 'body {}',
        'relative root is fixed at construction');
}
write_file("$dir/published.txt", 'linked');
SKIP: {
    skip 'symlinks unavailable', 1 unless symlink("$dir/published.txt", "$root/link.txt");
    is $client->get('/assets/link.txt')->content, 'linked', 'administrator-created symlinks are followed';
}
SKIP: {
    chmod 0000, "$root/index.html" or die $!;
    skip 'process can still read mode-000 files', 1 if -r "$root/index.html";
    is $client->get('/assets')->status, 403, 'an unreadable first index is neither skipped nor redirected';
}
chmod 0600, "$root/index.html" or die $!;
write_file("$root/site.css", 'updated');
is $client->get('/assets/site.css')->content, 'updated';

SKIP: {
    skip 'static files example uses Perl 5.40', 2 if $] < 5.040;
    local $ENV{PAGI_HOME};
    my $example = do './examples/app/static-files.pl' or die $@ || $!;
    my $demo = PAGI::Test::Client->new(app => $example);
    like $demo->get('/assets/')->content, qr/site\.css/;
    is $demo->get('/assets/site.css')->header('content-type'), 'text/css';
}
done_testing;

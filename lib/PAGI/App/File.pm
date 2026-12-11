package PAGI::App::File;

use v5.24;
use warnings;
use parent 'PAGI::App';
use Carp ();
use Errno qw(EACCES ENOENT ENOTDIR EPERM);
use Fcntl qw(S_ISDIR S_ISREG);
use File::Spec;
use Future::AsyncAwait;
use URI ();
use PAGI::HTTPConnection ();
use PAGI::Response::File ();
use PAGI::Response::Redirect ();
use PAGI::Response::Text ();

my $missing = PAGI::Response::Text->new(status => 404, content => 'Not Found');
my $forbidden = PAGI::Response::Text->new(status => 403, content => 'Forbidden');
my $method_error = PAGI::Response::Text->new(status => 405, content => 'Method Not Allowed',
    headers => [['allow', 'GET, HEAD']]);

sub BUILD {
    my ($self, $args) = @_;
    my $root = $ENV{PAGI_APP_FILE_ROOT};
    $root = '.' unless length $root;
    $root = $args->{root} if exists $args->{root};
    Carp::croak('root must name a directory') unless defined $root && length $root;
    $self->{root} = File::Spec->rel2abs($root);
    $self->{allow_hidden} = $args->{allow_hidden};
    $self->{index} = $args->{index} // $self->default_index;
}

sub default_index { return ['index.html', 'index.htm'] }

sub file_response {
    my ($self, $path) = @_;
    return PAGI::Response::File->new(path => $path);
}

# scope.path is already decoded and relative to the mount.
sub _under_root {
    my ($self, $base, $path) = @_;
    my @parts;
    for my $part (split m{[\\/]}, $path) {
        next if $part eq '' || $part eq '.';
        return undef if $part =~ /\0/ || $part =~ /\A\.{2,}\z/;
        return undef if !$self->{allow_hidden} && $part =~ /\A\./;
        # Win32 aliases trailing dots/spaces and gives colons and device names
        # special meaning even when they occur below a directory.
        if ($^O eq 'MSWin32') {
            return undef if $part =~ /[. ]\z|:/;
            return undef if $part =~ /\A(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|\z)/i;
        }
        my ($volume) = File::Spec->splitpath($part);
        return undef if length($volume) || File::Spec->file_name_is_absolute($part);
        push @parts, $part;
    }
    return $base unless @parts;
    my $candidate = File::Spec->catfile($base, @parts);
    # Preserve the directory intent in "/file/" and "/file/." through stat.
    if ($path =~ m{[\\/]\.?\z}) {
        my ($volume, $dir) = File::Spec->splitpath($candidate, 1);
        return File::Spec->catpath($volume, $dir, File::Spec->curdir);
    }
    return $candidate;
}

sub _kind {
    my ($path) = @_;
    my @stat = stat $path;
    unless (@stat) {
        return 'missing' if $! == ENOENT || $! == ENOTDIR;
        return 'forbidden' if $! == EACCES || $! == EPERM;
        Carp::croak("Cannot inspect $path: $!");
    }
    return 'directory' if S_ISDIR($stat[2]);
    return 'missing' unless S_ISREG($stat[2]);
    return -r _ ? 'file' : 'forbidden';
}

sub _response_for_path {
    my ($self, $scope) = @_;
    my $path = $self->_under_root($self->{root}, $scope->{path});
    return $forbidden unless defined $path;
    my $kind = _kind($path);
    return $forbidden if $kind eq 'forbidden';
    return $self->file_response($path) if $kind eq 'file';
    if ($kind eq 'directory') {
        for my $name (@{ $self->{index} }) {
            my $index = $self->_under_root($path, $name);
            next unless defined $index;
            my $candidate = _kind($index);
            return $forbidden if $candidate eq 'forbidden';
            next unless $candidate eq 'file';
            return $self->file_response($index) if ($scope->{raw_path} // $scope->{path}) =~ m{/\z};
            my $target = URI->new(PAGI::HTTPConnection->new(scope => $scope)->request_uri);
            $target->path($target->path . '/');
            return PAGI::Response::Redirect->new(status => 308, url => $target);
        }
    }
    return $missing;
}

async sub call {
    my ($self, $scope, $receive, $send) = @_;
    Carp::croak('File requires an http scope') unless $scope->{type} eq 'http';
    my $method = $scope->{method};
    my $response = $method eq 'GET' || $method eq 'HEAD'
        ? $self->_response_for_path($scope)
        : $method_error;
    await $response->call($scope, $receive, $send);
}

1;

__END__

=encoding UTF-8

=head1 NAME

PAGI::App::File - Serve static files from a directory

=head1 SYNOPSIS

    use PAGI::App::File;
    use PAGI::App::URLMap;

    my $map = PAGI::App::URLMap->new;
    $map->mount('/assets' => PAGI::App::File->new(root => 'public'));
    my $app = $map->to_app;

=head1 DESCRIPTION

A GET for F</assets/site.css> in the example serves F<public/site.css>.
The app uses the decoded path below its mount to select a readable regular
file. L<PAGI::Response::File> supplies the media type, conditional responses,
byte ranges and delivery. HEAD uses the same file metadata and the server
suppresses the body. Other HTTP methods receive 405 with C<Allow: GET, HEAD>.

=head1 CONSTRUCTOR

An explicit C<root> takes precedence. If you omit it, the app uses
C<PAGI_APP_FILE_ROOT>, or the current directory when that variable is
unset or empty. Relative roots are resolved at construction against the
current directory, independently of C<PAGI_HOME>.

Point the root at a tree whose contents you control. As on a normal
filesystem lookup, a symbolic link placed there can publish a target outside
the tree.

For a directory, the app tries C<index.html> and then C<index.htm>. Supply
C<< index => ['home.html'] >> to choose other names, or C<< index => [] >>
to disable index lookup. A missing file or a directory without an eligible
index gets a 404. An unreadable file gets a 403.

When the app finds a readable index, it redirects a directory URL such as
C</assets/docs?lang=en> to C</assets/docs/?lang=en> with a 308. This lets
relative links in the index resolve inside F<docs/>. At the mount itself,
C<URLMap> passes C</> for both spellings. The app uses C<raw_path> to tell
them apart when the server supplies it.

A request for a dotfile or a file inside a dot directory gets a 403. Hidden
index candidates are skipped. C<< allow_hidden => 1 >> makes those names
eligible. Parent traversal, NULs and components consisting of two or more
dots are forbidden even with hidden files enabled. Both slash and backslash
are treated as separators.

=head1 SUBCLASSING

=head2 default_index

Return an array reference of index names in lookup order. The constructor
uses it when the caller supplies no defined C<index>:

    package MyApp::Files {
        use parent 'PAGI::App::File';
        sub default_index { ['home.html', 'index.html'] }
    }

=head2 file_response($path)

Return the response for a readable file. C<$path> is the selected absolute
filename, including the index filename for a directory. For example, a
subclass can ask browsers to revalidate HTML pages:

    sub file_response {
        my ($self, $path) = @_;
        return $self->SUPER::file_response($path) unless $path =~ /\.html?\z/i;
        return PAGI::Response::File->new(path => $path,
            headers => [['cache-control', 'no-cache']]);
    }

=head1 COOKBOOK

=head2 Serve a directory under a URL prefix

Suppose your files live in F</srv/shop/public> and you want their URLs to
start with C</assets>:

    use PAGI::App::File;
    use PAGI::App::URLMap;

    my $map = PAGI::App::URLMap->new;
    $map->mount('/assets' => PAGI::App::File->new(root => '/srv/shop/public'));
    my $app = $map->to_app;

C<URLMap> removes the mount prefix. The file app receives the remaining
path and looks it up under its root. Assuming these files exist:

    Incoming request           Path the file app sees   File served
    GET /assets/               /                        /srv/shop/public/index.html
    GET /assets/css/shop.css   /css/shop.css            /srv/shop/public/css/shop.css
    GET /assets/help/          /help/                   /srv/shop/public/help/index.html

To let the deployment choose the public directory, omit C<root>:

    $map->mount('/assets' => PAGI::App::File->new);

With C<PAGI_APP_FILE_ROOT=/srv/shop/public>, a C<GET /assets/css/shop.css>
serves F</srv/shop/public/css/shop.css>.

For assets shipped beside your app's entry file, build the root with
L<PAGI::Utils/app_home> as in F<examples/app/static-files.pl>:

    use File::Spec;
    use PAGI::Utils qw(app_home);

    my $assets = File::Spec->catdir(app_home(__FILE__), 'assets');
    $map->mount('/assets' => PAGI::App::File->new(root => $assets));

=head2 Serve one particular file

Suppose C<GET /menu> should serve F</srv/shop/print/lunch.pdf>, and you
want the other files in F<print> to stay private. Match the URL in your
HTTP app and hand that one filename to L<PAGI::Response::File>:

    use PAGI::Response::File;
    use PAGI::Response::Text;

    my $menu = PAGI::Response::File->new(path => '/srv/shop/print/lunch.pdf');
    my $missing = PAGI::Response::Text->new(status => 404, content => 'Not Found');
    my $method_error = PAGI::Response::Text->new(status => 405,
        headers => [['allow', 'GET, HEAD']], content => 'Method Not Allowed');

    my $app = sub {
        my ($scope) = @_;
        return $missing->call(@_) unless $scope->{path} eq '/menu';
        return $method_error->call(@_) unless $scope->{method} =~ /\A(?:GET|HEAD)\z/;
        return $menu->call(@_);
    };

    Incoming request           Result
    GET /menu                  /srv/shop/print/lunch.pdf
    HEAD /menu                 Headers for the same PDF
    GET /menu/lunch.pdf        404
    GET /print/lunch.pdf       404

=cut

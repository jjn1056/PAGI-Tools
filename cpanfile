# PAGI-Tools dependencies. On the rebuild branch each one returns with the
# code that needs it.
# Install with: cpanm --installdeps .

requires 'perl', '5.024';  # see "Perl version support" in PAGI

# PAGI::App: the constructor, accessors with defaults, BUILD
requires 'Class::Tiny', '1.008';

# Shared refusal policy for TrustedHosts, ReverseProxy and HTTPSRedirect
requires 'Role::Tiny';

# PAGI::Middleware::RequestId: random bytes for generated IDs
requires 'Crypt::URandom', '0.36';

# PAGI::Middleware::GZip: one incremental encoder per response
requires 'Compress::Raw::Zlib';

# ConditionalGet and Response::File: HTTP dates, including older wire formats
requires 'HTTP::Date', '6.06';

# PAGI::HTTPConnection: query parameters in received order
requires 'Hash::MultiValue', '0.16';
# PAGI::HTTPConnection: HTTP and WebSocket URI objects
requires 'URI', '5.34';

# PAGI::Request::MultipartStream parses form-data incrementally
requires 'HTTP::MultiPartParser', '0.02';

# Applications are written against Futures, with async/await
requires 'Future', '0.54';
# Shared application work, private timers and the test client's deadlines
requires 'Future::Ready', '0.001000';
requires 'Future::AsyncAwait', '0.66';
# PAGI::Test::Client: runs the event loop an application waits on, and
# settles a send made after a scope has ended on a later turn of it
requires 'Future::IO', '0.23';

# PAGI::Test::Client: classes keep their imports out of their methods
requires 'namespace::autoclean', '0.31';
# PAGI::Response::JSON encodes with it; PAGI::Test::Client: json => request
# bodies, and a response's ->json
requires 'JSON::MaybeXS', '1.004003';

on 'test' => sub {
    requires 'Test2::V0', '0.000159';
    requires 'IO::Uncompress::Gunzip';
    # Fixtures that must be real module files live in t/lib
    requires 'Test::Lib', '0.003';
    # Tests that need files make them under ./tmp, kept when a test fails
    requires 'Test::TempDir::Tiny', '0.018';
    # PAGI::App's Moose subtests skip without these
    recommends 'Moose', '2.2200';
    recommends 'MooseX::NonMoose', '0.27';
};

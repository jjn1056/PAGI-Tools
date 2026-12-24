use v5.24;
use warnings;
use Test2::V0;
use PAGI::Test::Client;

plan skip_all => 'example requires Perl 5.40' if $] < 5.040;
my $app = do './examples/lifespan/resources.pl' or die $@ || $!;

subtest 'shutdown closes the log before removing its directory' => sub {
    local $ENV{PAGI_FAIL_OPEN};
    my $client = PAGI::Test::Client->new(app => $app, lifespan => 1);
    my $opened = warnings { $client->start };
    like $opened, [match(qr/^Created /), match(qr/^Opened /)];
    my ($dir) = $opened->[0] =~ /^Created (.+)/;
    ok -f "$dir/visits.log", 'log available during the lifespan';
    is $client->get('/')->text, "Visit recorded\n";
    open my $log, '<', "$dir/visits.log" or die "read visits: $!";
    like scalar <$log>, qr/^\d+\n$/, 'the timestamp is visible before shutdown';
    close $log;
    is warnings { $client->stop }, ["Closed $dir/visits.log\n", "Removed $dir\n"];
    ok !-e $dir, 'worker left no directory';
};

subtest 'a failed open releases the directory during startup' => sub {
    local $ENV{PAGI_FAIL_OPEN} = 1;
    my $client = PAGI::Test::Client->new(app => $app, lifespan => 'auto');
    my $error;
    my $log = warnings { $error = dies { $client->start } };
    like $error, qr/open .*visits\.log/;
    my ($dir) = $log->[0] =~ /^Created (.+)/;
    is $log, ["Created $dir\n", "Removed $dir\n"];
    ok !-e $dir, 'no shutdown needed';
};

done_testing;

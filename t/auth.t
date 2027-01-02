use v5.24;
use warnings;
use Test2::V0;
use Future;
use PAGI::Auth;
use PAGI::HTTPConnection;

package Local::Auth {
    use parent -norequire, 'PAGI::Auth';
    sub new {
        my $self = shift->SUPER::new(@_);
        $self->{initialized} = 1;
        return $self;
    }
    sub initialized { $_[0]{initialized} }
}

subtest 'identity and grants are independent' => sub {
    my $guest = bless {}, 'Local::Guest';
    my $public = PAGI::Auth->anonymous(user => $guest, failure => 0, scopes => ['catalog:read']);
    ok !$public->is_authenticated;
    is $public->user, exact_ref($guest);
    is $public->failure, 0;
    ok $public->has_scope('catalog:read');
    ok $public->has_any_scope('other', 'catalog:read');
    ok !$public->has_all_scopes('catalog:read', 'admin');

    my $row = { id => 1 };
    my $claims = { sub => 'alice' };
    my $reader = PAGI::Auth->authenticated(user => $row, scopes => ['notes:read']);
    my $editor = PAGI::Auth->authenticated(
        user => $row, scopes => ['notes:read', 'notes:write'], credentials => $claims);
    is $editor->user, exact_ref($reader->user);
    is $editor->credentials, exact_ref($claims);
    is $editor->failure, undef;
    ok $editor->has_all_scopes('notes:read', 'notes:write');
    ok !$reader->has_all_scopes('notes:read', 'notes:write');
    my $reason = bless {}, 'Local::Rejected';
    is(PAGI::Auth->anonymous(failure => $reason)->failure, exact_ref($reason));
};

subtest 'neither scope list can change authorization' => sub {
    my $grants = ['read', 'edit', 'read'];
    my $member = PAGI::Auth->authenticated(user => 0, scopes => $grants);
    push @$grants, 'admin';
    push @{$member->scopes}, 'publish';
    is $member->scopes, ['read', 'edit', 'read'];
    ok $member->is_authenticated;
    is $member->user, 0;
    is $member->credentials, undef;
    ok $member->has_all_scopes('read', 'read');
    ok !$member->has_any_scope('Read', 'admin', 'publish', 'authenticated');
    ok $member->has_all_scopes;
    ok !$member->has_any_scope;
    is(PAGI::Auth->anonymous->scopes, []);
    is(PAGI::Auth->anonymous->user, undef);
};

subtest 'named constructors own the flag and use the subclass constructor' => sub {
    for my $result (Local::Auth->authenticated(user => 0, is_authenticated => 0),
                    Local::Auth->anonymous(is_authenticated => 1),
                    Local::Auth->new(is_authenticated => '1', user => 'alice')) {
        isa_ok $result, ['Local::Auth'];
        ok $result->initialized;
        is !!$result->is_authenticated, !!defined($result->user);
    }
    ok !PAGI::Auth->new(is_authenticated => '0')->is_authenticated;
    ok(PAGI::Auth->new(is_authenticated => 1, user => '')->is_authenticated);
    ok !PAGI::Auth->new(is_authenticated => 0)->is_authenticated;
    like dies { PAGI::Auth->new }, qr/is_authenticated/;
    for my $bad (undef, 'false', '01', 2, Future->new) {
        like dies { PAGI::Auth->new(is_authenticated => $bad, user => 1) }, qr/is_authenticated/;
    }
    like dies { PAGI::Auth->authenticated(user => undef) }, qr/user/;
    like dies { PAGI::Auth->authenticated(user => 1, failure => 0) }, qr/failure/;
    like dies { PAGI::Auth->anonymous(credentials => 0) }, qr/credentials/;
    for my $bad (undef, 'read', {}, [undef], ['read', []]) {
        like dies { PAGI::Auth->anonymous(scopes => $bad) }, qr/scope/;
    }
};

sub no_guest { return }

subtest 'an empty list cannot shift the authentication flag' => sub {
    like dies { PAGI::Auth->anonymous(is_authenticated => 1, user => no_guest()) }, qr/pairs/;
    like dies { PAGI::Auth->authenticated(user => 1, scopes => no_guest()) }, qr/pairs/;
    like dies { PAGI::Auth->new(is_authenticated => 0, user => no_guest()) }, qr/pairs/;
};

subtest 'from returns the installed object or reports a configuration error' => sub {
    my $result = Local::Auth->anonymous;
    my $scope = { 'pagi.auth' => $result };
    is(PAGI::Auth->from({ %$scope }), exact_ref($result));
    is(PAGI::Auth->from(PAGI::HTTPConnection->new(scope => $scope)), exact_ref($result));
    like dies { PAGI::Auth->from({}) }, qr/Authentication/;
    my $error = dies { PAGI::Auth->from({'pagi.auth' => 'private-value'}) };
    like $error, qr/auth/i;
    unlike $error, qr/private-value/;
    like dies { PAGI::Auth->from({'pagi.auth' => bless {}, 'Other'}) }, qr/auth/i;
};

done_testing;

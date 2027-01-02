package PAGI::Headers::Authorization;

use v5.24;
use warnings;

sub _new {
    my $class = shift;
    return bless { @_ }, $class;
}

sub scheme          { $_[0]{scheme} }
sub is_basic        { ($_[0]{scheme} // '') eq 'basic' }
sub is_bearer       { ($_[0]{scheme} // '') eq 'bearer' }
sub is_malformed    { $_[0]{malformed} // 0 }
sub has_credentials { defined $_[0]{token} || defined $_[0]{username} }
sub token           { $_[0]{token} }
sub username        { $_[0]{username} }
sub password        { $_[0]{password} }

1;

__END__

=head1 NAME

PAGI::Headers::Authorization - Parsed credentials submitted by a client

=head1 SYNOPSIS

    use v5.40;

    sub identify ($conn) {
        my $field = $conn->headers->authorization;
        return malformed() if $field->is_malformed;
        return verify_token($field->token) if $field->is_bearer;
        return verify_password($field->username, $field->password) if $field->is_basic;
        return guest();
    }

=head1 DESCRIPTION

L<PAGI::Headers/authorization> always returns an object. Use its predicates
even if there is no field. The application verifies any credentials before
using them to establish identity.

=head1 METHODS

=head2 scheme

Lowercase scheme name, or C<undef> for an absent, filtered out, repeated
or unrecognizable field. An unfiltered read reports other scheme names
without interpreting their credentials.

=head2 is_basic, is_bearer

Identify the scheme even when its credentials are malformed. Check
C<is_malformed> first when dispatching to verifiers.

=head2 is_malformed

True for repeated fields, a missing or invalid scheme in a supplied field,
or invalid syntax for the selected Basic or Bearer credentials.

=head2 has_credentials

True when the reader extracted a token or a username and password.
The token C<0> and empty Basic components count as values.

=head2 token

The opaque Bearer token in its original case, or C<undef>.

=head2 username, password

Basic credentials as bytes, split at the first colon. Each is C<undef>
when unavailable. The application decides how to interpret the bytes.

=cut

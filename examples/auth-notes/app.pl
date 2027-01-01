use v5.40;
use Future;
use PAGI::App::URLMap;
use PAGI::Auth;
use PAGI::Auth::Backend;
use PAGI::Headers;
use PAGI::Middleware::Authentication;
use PAGI::Middleware::ErrorHandler;
use PAGI::Response::JSON;
use PAGI::Response::Text;

package NotesDemo::Guest {
    use Class::Tiny;
    sub display_name ($self) { 'Guest' }
}

package NotesDemo::Member {
    use Class::Tiny qw(identity display_name);
}

package NotesDemo::TokenStore {
    sub new ($class, %extra) {
        my $alice = NotesDemo::Member->new(identity => 'alice', display_name => 'Alice');
        my $bot = NotesDemo::Member->new(identity => 'export-bot', display_name => 'Note exporter');
        return bless {
            'alice-reader'   => {user => $alice, scopes => ['notes:read']},
            'alice-editor'   => {user => $alice, scopes => ['notes:read', 'notes:write']},
            'export-service' => {user => $bot, scopes => ['notes:read']},
            'expired-token'  => {expired => 1},
            %extra,
        }, $class;
    }

    sub find ($self, $token) {
        return Future->done($self->{$token});
    }
}

package NotesDemo::Library {
    sub new ($class) {
        return bless {notes => [
            {id => 1, author_id => 'alice', text => 'All notes in this demo are public.'},
        ]}, $class;
    }

    sub all_published ($self) {
        return Future->done([map { +{%$_} } $self->{notes}->@*]);
    }

    sub publish ($self, $author_id, $data) {
        my $note = {
            id => 1 + $self->{notes}->@*,
            author_id => $author_id,
            text => $data->{text},
        };
        push $self->{notes}->@*, $note;
        return Future->done({%$note});
    }
}

package NotesDemo {
    use Future::AsyncAwait;

    sub token_backend ($store, $guest) {
        return PAGI::Auth::Backend->from_code(async sub ($conn) {
            my $field = $conn->headers->authorization('Bearer');
            return PAGI::Auth->anonymous(user => $guest, failure => 'invalid_request')
                if $field->is_malformed;
            return PAGI::Auth->anonymous(user => $guest)
                unless $field->has_credentials;

            my $record = await $store->find($field->token);
            return PAGI::Auth->anonymous(user => $guest, failure => 'invalid_token')
                unless defined $record;
            return PAGI::Auth->anonymous(user => $guest, failure => 'expired_token')
                if $record->{expired};

            return PAGI::Auth->authenticated(
                user        => $record->{user},
                scopes      => $record->{scopes},
                credentials => $record,
            );
        });
    }

    sub challenge ($failure) {
        my $malformed = ($failure // '') eq 'invalid_request';
        my @params = (realm => 'notes');
        push @params, error => ($malformed ? 'invalid_request' : 'invalid_token') if defined $failure;
        return PAGI::Response::JSON->new(
            status  => $malformed ? 400 : 401,
            content => {error => $malformed ? 'Malformed Authorization header.' : 'Please authenticate.'},
            headers => ['www-authenticate' => PAGI::Headers->www_authenticate('Bearer', @params)],
        );
    }

    sub insufficient_scope (@names) {
        return PAGI::Response::JSON->new(
            status  => 403,
            content => {error => 'Insufficient permissions.'},
            headers => ['www-authenticate' => PAGI::Headers->www_authenticate(
                'Bearer', realm => 'notes', error => 'insufficient_scope', scope => join(' ', @names),
            )],
        );
    }
}

package NotesDemo::Endpoint {
    use parent 'PAGI::App::Endpoint::HTTP';
    use Future::AsyncAwait;

    # URLMap strips the matched prefix. Each endpoint serves only its mount.
    async sub dispatch ($self, $req) {
        return PAGI::Response::Text->new(status => 404, content => 'Not Found')
            unless $req->path eq '/';
        return await $self->SUPER::dispatch($req);
    }
}

package NotesDemo::Me {
    use parent -norequire, 'NotesDemo::Endpoint';

    sub get ($self, $req) {
        my $auth = PAGI::Auth->from($req);
        return NotesDemo::challenge($auth->failure) unless $auth->is_authenticated;
        return PAGI::Response::JSON->new(content => {
            user_id      => $auth->user->identity,
            display_name => $auth->user->display_name,
            scopes       => $auth->scopes,
        });
    }
}

package NotesDemo::Notes {
    use parent -norequire, 'NotesDemo::Endpoint';
    use Class::Tiny qw(library);
    use Future::AsyncAwait;

    async sub get ($self, $req) {
        my $auth = PAGI::Auth->from($req);
        return PAGI::Response::JSON->new(content => {
            viewer => $auth->user->display_name,
            notes  => await $self->library->all_published,
        });
    }

    async sub post ($self, $req) {
        my $auth = PAGI::Auth->from($req);
        return NotesDemo::challenge($auth->failure) unless $auth->is_authenticated;
        my @required = qw(notes:read notes:write);
        return NotesDemo::insufficient_scope(@required) unless $auth->has_all_scopes(@required);

        my $data = await $req->json;
        return PAGI::Response::JSON->new(status => 400, content => {error => 'Provide note text.'})
            unless ref($data) eq 'HASH' && defined $data->{text}
                && !ref($data->{text}) && $data->{text} =~ /\S/;
        my $note = await $self->library->publish($auth->user->identity, $data);
        return PAGI::Response::JSON->new(status => 201, content => $note);
    }
}

package NotesDemo::Export {
    use parent -norequire, 'NotesDemo::Endpoint';
    use Class::Tiny qw(library);
    use Future::AsyncAwait;

    async sub get ($self, $req) {
        my $auth = PAGI::Auth->from($req);
        return NotesDemo::challenge($auth->failure) unless $auth->is_authenticated;
        return NotesDemo::insufficient_scope('notes:read') unless $auth->has_scope('notes:read');
        return PAGI::Response::JSON->new(content => {notes => await $self->library->all_published});
    }
}

package NotesDemo {
    sub build_app ($store, $library) {
        my $map = PAGI::App::URLMap->new;
        $map->mount('/notes'        => NotesDemo::Notes->new(library => $library));
        $map->mount('/notes/export' => NotesDemo::Export->new(library => $library));
        $map->mount('/me'           => NotesDemo::Me->new);
        my $auth = PAGI::Middleware::Authentication->new(
            backend => token_backend($store, NotesDemo::Guest->new),
        );
        return PAGI::Middleware::ErrorHandler->new->wrap($auth->wrap($map));
    }
}

NotesDemo::build_app(NotesDemo::TokenStore->new, NotesDemo::Library->new);

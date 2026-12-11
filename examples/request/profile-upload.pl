#!/usr/bin/env perl
# pagi-server --app examples/request/profile-upload.pl --port 5000
# curl -F display_name=Pat -F avatar=@photo.jpg http://localhost:5000/

use v5.40;
use Future::AsyncAwait;
use Digest::SHA qw(sha256_hex);
use PAGI::Request;
use PAGI::Response::JSON;
use PAGI::Middleware::ErrorHandler;

my $app = async sub ($scope, $receive, $send) {
    my $req = PAGI::Request->new(scope => $scope, receive => $receive);
    my $name = await $req->form_param('display_name');
    my $avatar = await $req->upload('avatar');
    my $profile = { display_name => $name };
    if (defined $avatar) {
        $profile->{avatar} = {
            declared_type => $avatar->headers->get_single('Content-Type'),
            size => $avatar->size,
            sha256 => sha256_hex(await $avatar->bytes),
        };
    }
    await PAGI::Response::JSON->new(content => $profile)->call($scope, $receive, $send);
};

PAGI::Middleware::ErrorHandler->new->wrap($app);

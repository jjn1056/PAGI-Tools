use v5.24;
use warnings;
use Test::More;
use Future;
use Future::AsyncAwait;
use Future::Interest;
use Scalar::Util qw(weaken);


async sub collect {
    my ($interest, $view) = @_;
    my @rows = await $view;
    return $interest->was_withdrawn($view) ? 'withdrawn' : \@rows;
}

async sub first_value {
    my ($interest, $source) = @_;
    my $row = await $interest->observe($source);
    return $row;
}

subtest 'two indistinguishable empty lists with different histories' => sub {
    for my $trigger (qw(withdraw until)) {
        my ($signal, $done, $idle) = map { Future->new } 1..3;
        my $interest = Future::Interest->new(until => $signal);
        my $early = $interest->observe($done);
        my $late = $interest->observe($idle);
        $done->done;
        $trigger eq 'withdraw' ? $interest->withdraw : $signal->done('closed');
        $idle->done('late work');
        is_deeply [$early->get], [], "$trigger, successful search was empty";
        is_deeply [$late->get], [], "$trigger, no result after withdrawal";
        is_deeply scalar collect($interest, $early)->get, [], 'completed result survives later withdrawal';
        is scalar collect($interest, $late)->get, 'withdrawn', 'late work cannot change a withdrawn wait';
        ok !Future::Interest->was_withdrawn($idle), 'the source is untouched';
        ok !Future::Interest->was_withdrawn($signal), 'the external signal is untouched';
    }
};

subtest 'value and context' => sub {
    for my $payload ([], [undef], [0], [''], [0, undef, 'last'], [[1,2]]) {
        my $source = Future->new;
        my $i = Future::Interest->new;
        my $list = collect($i, $i->observe($source));
        my $scalar = first_value($i, $source);
        $source->done(@$payload);
        is_deeply scalar $list->get, $payload, 'forward the complete list';
        is_deeply scalar $scalar->get, $payload->[0], 'scalar await returns the first value';
        is_deeply scalar collect($i, $i->observe($source))->get, $payload, 'already ready work';
    }
};

subtest 'state is set before completion runs user code' => sub {
    my ($source, $signal) = (Future->new, Future->new);
    my $i = Future::Interest->new(until => $signal);
    my $a = $i->observe($source);
    my $b = $i->observe($source);
    my $reader = collect($i, $b);
    my @seen;
    $a->on_done(sub {
        push @seen, $i->was_withdrawn($a) ? 'withdrawn' : 'success';
        $i->withdraw;
    });
    $b->on_done(sub { push @seen, $i->was_withdrawn($b) ? 'withdrawn' : 'success' });
    $source->done;
    is_deeply \@seen, [qw(success withdrawn)], 'first delivery can withdraw a second wait inline';
    is scalar $reader->get, 'withdrawn', 'suspended caller sees the marker at resume';
    $i->withdraw;
    ok !$i->was_withdrawn($a), 'same interest, earlier successful view';
    ok $i->was_withdrawn($b), 'same interest, later withdrawn view';
    ok !$signal->is_ready, 'borrowed signal remains open';
    ok $i->was_withdrawn($i->observe($source)), 'withdrawal wins when both already ready';
};

subtest 'independent viewers, failures and direct cancellation' => sub {
    my ($source, $end) = (Future->new, Future->new);
    my $i = Future::Interest->new(until => $end);
    my $j = Future::Interest->new(until => $end);
    my $cancelled = $i->observe($source);
    my $left = $i->observe($source);
    my $right = $j->observe($source);
    ok !$i->was_withdrawn($left), 'pending';
    $cancelled->cancel;
    $i->withdraw;
    ok $cancelled->is_cancelled && !$i->was_withdrawn($cancelled), 'direct cancellation stays cancellation';
    ok $i->was_withdrawn($left) && !$right->is_ready, 'only one display left';
    $source->fail("worker failed\n", 'db', 7);
    is_deeply [$right->failure], ["worker failed\n", 'db', 7], 'original failure details';
    $end->done;
    ok !$j->was_withdrawn($right), 'later signal cannot hide failure';
    for my $target (qw(source signal)) {
        for my $operation (qw(cancel fail)) {
            my ($work, $signal) = (Future->new, Future->new);
            my $k = Future::Interest->new(until => $signal);
            my $view = $k->observe($work);
            my $input = $target eq 'signal' ? $signal : $work;
            $operation eq 'cancel' ? $input->cancel : $input->fail("failed\n", 'test', 99);
            ok $view->is_failed && !$k->was_withdrawn($view), "$operation on $target is visible";
            my @failure = $view->failure;
            is_deeply \@failure, ["failed\n", 'test', 99] if $operation eq 'fail';
        }
    }
};

subtest 'retaining the result does not retain the interest or the source' => sub {
    my $end = Future->new;
    my $i = Future::Interest->new(until => $end);
    my $source = Future->new;
    my $view = $i->observe($source);
    $i->withdraw;
    weaken($source); weaken($end); weaken($i);
    ok !defined($source) && !defined($end) && !defined($i), 'only the view is needed';
    ok(Future::Interest->was_withdrawn($view), 'query after dropping the consumer');
};

done_testing;

#!/usr/bin/perl

use warnings;
use strict;
use Test::More;
use POSIX;
use FindBin;
use Mojo::File qw(tempfile path);
use lib ("$FindBin::Bin/lib", "../lib", "lib");

use Mojo::IOLoop::ReadWriteProcess              qw(process);
use Mojo::IOLoop::ReadWriteProcess::Test::Utils qw(attempt);
use Mojo::IOLoop;

use Mojo::IOLoop::ReadWriteProcess::Session qw(session);

sub open_fds {
  opendir my $dh, "/proc/$$/fd" or return;
  my @fds = grep { /\A\d+\z/ } readdir $dh;
  return scalar @fds;
}

subtest register => sub {
  my $s = session;
  my $p = process(sub { });
  $s->register(1 => $p);

  is_deeply ${$s->process_table()->{1}}, $p, 'Equal' or die diag explain $s;

  ${$s->process_table()->{1}}->{foo} = 'bar';

  is $p->{foo}, 'bar';

  session->resolve(1)->{foo} = 'kaboom';

  is $p->{foo}, 'kaboom';
};

subtest unregister => sub {
  session->clean();

  my $p = process(sub { });
  session->register(1 => $p);

  is_deeply ${session->process_table()->{1}}, $p, 'Equal'
    or die diag explain session();

  session->unregister(1);
  is session->all()->size, 0;
  is session->resolve(1),  undef;

  session->register(1 => $p);
  is session->all()->size, 1;

  session->clean();
  is session->all()->size, 0;
};

subtest disable => sub {
  local $SIG{CHLD} = 'DEFAULT';

  session->enable();
  is session->handler, 'DEFAULT', 'previous handler saved';

  isnt $SIG{CHLD}, 'DEFAULT', 'Handler has changed';
  session->disable();
  is $SIG{CHLD}, 'DEFAULT', 'handler restored';
};

subtest reset => sub {
  session->reset;

  my @p = (process(sub { }), process(sub { }), process(sub { }),);
  session->register(1 => $p[0]);
  session->register(2 => $p[1]);
  session->register(3 => $p[2]);
  session->orphans->{5} = 1;

  is session->all->size, 4, 'There are 4 processes';
  session->reset();

  is session->all->size, 0, 'Reset cleaned up processes';

  session->on(foo => sub { 'bar' });

  is((values %{session->{events}}), 1, '1 event is present');
  session->reset();
  is((values %{session->{events}}), 0, '0 events are present');

};

subtest protect => sub {

  my $handler;
  session->on(protect => sub { shift; $handler = pop @{shift()} });
  session->protect(sub { });
  is $handler, SIGCHLD;

  Mojo::IOLoop::ReadWriteProcess::Session->new->protect(sub { });
  is $handler, SIGCHLD;

  Mojo::IOLoop::ReadWriteProcess::Session::protect(sub { });
  is $handler, SIGCHLD;

  session->protect(sub { } => SIGTERM);
  is $handler, SIGTERM;

  Mojo::IOLoop::ReadWriteProcess::Session->new->protect(sub { } => SIGTERM);
  is $handler, SIGTERM;

  Mojo::IOLoop::ReadWriteProcess::Session::protect(sub { } => SIGTERM);
  is $handler, SIGTERM;

};

subtest 'reference cycle leak' => sub {
  session->clean();

  $MyTestProcess::destroyed = 0;
  {

    package MyTestProcess;
    use Mojo::Base 'Mojo::IOLoop::ReadWriteProcess';
    sub DESTROY { $MyTestProcess::destroyed++; shift->SUPER::DESTROY }
  }

  {
    my $p = MyTestProcess->new();
    session->register(12345 => $p);
    is session->all_processes->size, 1, 'one process in session';
  }

  is $MyTestProcess::destroyed, 1,
    'process was destroyed when going out of scope';
  is session->all_processes->size, 0, 'session has no active processes';

  # Exercise clean() with undefined process and defined orphan for 100% coverage
  session->orphans->{54321} = MyTestProcess->new();
  session->clean();
  is session->all_processes->size, 0, 'clean cleared everything';
};

subtest 'unregister on stop' => sub {
  session->clean;

  my $p = process(sub { sleep 60 });
  $p->start;
  my $pid = $p->pid;
  is session->resolve($pid), $p, 'running process is registered';

  $p->stop;
  is session->resolve($pid),       undef, 'stopped process is unregistered';
  is session->all_processes->size, 0,     'session has no processes left';
};

subtest 'stale stop event keeps newer registration of a reused pid' => sub {
  session->clean;

  my $old = process(sub { });
  my $new = process(sub { });
  session->register(4321 => $old);
  session->register(4321 => $new);

  $old->emit('stop');
  is session->resolve(4321), $new, 'newer registration is kept';
};

subtest 'stop event handler does not leak process or file descriptors' => sub {
  plan skip_all => 'requires /proc' unless -d "/proc/$$/fd";
  session->clean;

  $MyTestProcess::destroyed = 0;
  my $fds_before = open_fds();
  my $pid;
  {
    my $p = MyTestProcess->new(code => sub { print "output\n" });
    $p->on(stop => sub { shift->read_stdout });
    $p->start;
    $pid = $p->pid;
    $p->wait;
  }

  is session->resolve($pid), undef, 'stopped process is unregistered';
  is $MyTestProcess::destroyed, 1,
    'process with stop handler is destroyed after going out of scope';
  is open_fds(),                   $fds_before, 'no file descriptors leaked';
  is session->all_processes->size, 0, 'session has no active processes';
};

done_testing();

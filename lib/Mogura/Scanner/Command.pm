package Mogura::Scanner::Command;
use Mojo::Base -base;

use IO::Handle ();
use IO::Select;
use POSIX qw(setsid WNOHANG);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);

sub run {
    my ($self, $arguments, %options) = @_;

    # Callers supply an absolute executable and an argument array. No command
    # is interpreted by a shell, including strings obtained from guest files.
    die 'Invalid command' unless ref $arguments eq 'ARRAY' && $arguments->[0] =~ m{\A/};
    pipe my $reader, my $writer or die "pipe: $!";
    pipe my $errors, my $diagnostics or die "pipe: $!";
    for my $pipe ($reader, $errors) {
        defined $pipe->blocking(0) or die "Set command output pipe to nonblocking: $!";
    }
    my $pid = fork;
    die "fork: $!" unless defined $pid;

    if ($pid == 0) {
        close $reader;
        close $errors;
        eval { $self->_exec_child($arguments, $writer, $diagnostics, \%options) };
        print STDERR $@;
        POSIX::_exit(127);
    }

    close $writer;
    close $diagnostics;

    # Commands such as pvs can emit warnings alongside a valid JSON report.
    # Drain both pipes concurrently and enforce one shared memory limit.
    my $pipes = IO::Select->new($reader, $errors);
    my ($output, $stderr) = ('', '');
    my $drain = sub {
        my ($wait) = @_;
        unless ($pipes->count) {
            sleep $wait if $wait;
            return 0;
        }
        my @ready = $pipes->can_read($wait);
        for my $pipe (@ready) {
            my $n = sysread($pipe, my $chunk, 65536);
            unless (defined $n) {
                next if $!{EAGAIN} || $!{EINTR};
                die "Read command output: $!";
            }
            if (!$n) { $pipes->remove($pipe); next }
            if ($pipe == $reader) { $output .= $chunk }
            else { $stderr .= $chunk }
            die 'Command output exceeds 16 MiB'
                if length($output) + length($stderr) > 16 * 1024 * 1024;
        }
        return scalar @ready;
    };
    my ($status, $failure);
    my $succeeded = eval {
        $status = $self->_wait_for_exit($pid, $drain, $arguments->[0], $options{timeout} // 30);
        1;
    };
    $failure = $@ || 'Command interrupted' unless $succeeded;

    if ($failure || !defined $status) {
        $self->_terminate_child($pid);
    }
    else {
        # A successful CLI must not leave descendants running after its own
        # process exits. These signals address the session created in the child.
        kill 'TERM', -$pid;
        kill 'KILL', -$pid;
    }

    die $failure if $failure;

    # The child may have written between the last nonblocking read and reap.
    1 while $drain->(0);
    die "Command failed ($status): $arguments->[0]\n$stderr$output" if $status;
    return $output;
}

sub _exec_child {
    my ($self, $arguments, $writer, $diagnostics, $options) = @_;

    # A separate process group lets timeout and stop handling terminate the
    # CLI's descendants as well as its immediate process.
    setsid() >= 0 or die "setsid: $!";
    my $directory = $options->{cwd} // '/';
    chdir($directory) or die "chdir: $!";

    # Only Mogura's explicit environment reaches the CLI. HOME and cwd point
    # outside the guest, so neither tool discovers guest-controlled settings.
    %ENV = (
        PATH => '/usr/sbin:/usr/bin:/sbin:/bin',
        LANG => 'C',
        HOME => $directory,
        %{$options->{env} // {}},
    );
    open STDIN, '<', '/dev/null' or die "stdin: $!";
    if ($options->{stdout}) {
        open STDOUT, '>', $options->{stdout} or die "stdout: $!";
    }
    else {
        open STDOUT, '>&', $writer or die "stdout: $!";
    }
    if ($options->{log}) {
        open STDERR, '>>', $options->{log} or die "stderr: $!";
    }
    else {
        open STDERR, '>&', $diagnostics or die "stderr: $!";
    }
    close $writer;
    close $diagnostics;

    if (defined(my $limit = $options->{file_limit})) {
        $arguments = ['/usr/bin/prlimit', "--fsize=$limit:$limit", '--', @$arguments];
    }
    exec {$arguments->[0]} @$arguments;
    die "exec $arguments->[0]: $!";
}

sub _wait_for_exit {
    my ($self, $pid, $drain, $executable, $timeout) = @_;

    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $timeout;
    while (1) {

        return $? if waitpid($pid, WNOHANG) == $pid;
        die "Command timed out: $executable" if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $drain->(0.05);
    }
}

sub _terminate_child {
    my ($self, $pid) = @_;

    kill 'TERM', -$pid;

    # A stop can arrive before setsid(), when no child process group exists.
    kill 'TERM', $pid;

    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 2;
    my $reaped;
    while (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
        if (waitpid($pid, WNOHANG) == $pid) {
            $reaped = 1;
            last;
        }
        sleep 0.05;
    }

    # Descendants may survive their parent's exit. Kill the group regardless,
    # but never signal an already reaped PID that the OS could have reused.
    kill 'KILL', -$pid;
    unless ($reaped) {
        kill 'KILL', $pid;
        waitpid($pid, 0);
    }
}

1;

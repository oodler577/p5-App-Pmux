package App::Pmux::Unix;
use 5.010;
use strict;
use warnings;
use POSIX ();
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use IO::Socket::UNIX;
use IO::Select;
use Socket qw(SOCK_STREAM);

sub nonblocking {
    my ($class,$fh) = @_;
    defined(fcntl($fh, F_SETFL, fcntl($fh, F_GETFL, 0) | O_NONBLOCK))
        or die "Cannot set nonblocking I/O: $!\n";
}
sub fd { return fileno($_[1]) }
sub read_bytes { my ($class,$fh,$buffer)=@_; return sysread($fh,$$buffer,65536) }
sub write_bytes { return syswrite($_[1],$_[2]) }
sub close_handle { close $_[1] }
sub binary { binmode $_[1] }
sub accept_handle { return $_[1]->accept }
sub input_handle { return \*STDIN }
sub interactive { return -t STDIN && -t STDOUT }
sub screen_write { return App::Pmux::write_all(\*STDOUT,$_[1]) }
sub wait_io {
    my ($class,$read,$write,$timeout)=@_;
    my ($r,$w)=IO::Select->select(IO::Select->new(@$read),IO::Select->new(@$write),undef,$timeout);
    return ($r || [],$w || []);
}
sub connect_server {
    return IO::Socket::UNIX->new(Type=>SOCK_STREAM,Peer=>$_[1]);
}
sub listen_server {
    return IO::Socket::UNIX->new(Type=>SOCK_STREAM,Local=>$_[1],Listen=>20);
}
sub daemonize {
    my ($class,$callback) = @_;
    my $pid=fork();
    die "Cannot start server: $!\n" unless defined $pid;
    return $pid if $pid;
    POSIX::setsid() >= 0 or POSIX::_exit(1);
    open STDIN,'<','/dev/null' or POSIX::_exit(1);
    open STDOUT,'>','/dev/null' or POSIX::_exit(1);
    open STDERR,'>&',\*STDOUT or POSIX::_exit(1);
    $callback->();
    POSIX::_exit(0);
}
sub _pty {
    require IO::Pty;
    IO::Pty->VERSION(1.31);
    return IO::Pty->new || die "Cannot open a pseudoterminal: $!\n";
}
sub spawn {
    my ($class,$options,$width,$height,$directory,@command) = @_;
    my $pty=_pty();
    $pty->set_winsize($height,$width,0,0);
    my $pid=fork();
    die "Cannot start pane: $!\n" unless defined $pid;
    if (!$pid) {
        eval {
            $SIG{PIPE}=$SIG{TERM}=$SIG{INT}=$SIG{HUP}='DEFAULT';
            $pty->make_slave_controlling_terminal;
            my $slave=$pty->slave or die "Cannot open terminal: $!\n";
            $SIG{TTOU}='IGNORE';
            POSIX::tcsetpgrp(fileno($slave),getpgrp) >= 0 or die "Foreground terminal: $!\n";
            $SIG{TTOU}='DEFAULT';
            open STDIN,'<&',$slave or die "Pane stdin: $!\n";
            open STDOUT,'>&',$slave or die "Pane stdout: $!\n";
            open STDERR,'>&',$slave or die "Pane stderr: $!\n";
            close $pty;
            close $slave if fileno($slave)>2;
            chdir($directory) or die "Cannot enter $directory: $!\n";
            $ENV{TERM}=$options->{'default-terminal'};
            my $shell=$options->{'default-shell'};
            @command=($shell) unless @command;
            exec {$command[0]} @command;
            die "Cannot run $command[0]: $!\n";
        };
        print STDERR $@;
        POSIX::_exit(127);
    }
    $pty->close_slave;
    $class->nonblocking($pty);
    return {fh=>$pty,pid=>$pid};
}
sub resize {
    my ($class,$child,$width,$height)=@_;
    $child->{fh}->set_winsize($height,$width,0,0);
}
sub stop {
    my ($class,$child)=@_;
    close $child->{fh};
    kill 'HUP',-$child->{pid} if $child->{pid};
}
sub size {
    require IO::Tty::Constant;
    my $size="\0" x 8;
    if (ioctl(STDOUT,IO::Tty::Constant::TIOCGWINSZ(),$size)) {
        my ($rows,$cols)=unpack('S2',$size);
        return ($cols,$rows) if $rows && $cols;
    }
    return (80,24);
}
sub raw {
    my ($class)=@_;
    die "An interactive terminal is required. Use -d for a detached session.\n" unless -t STDIN && -t STDOUT;
    my $saved=POSIX::Termios->new;
    $saved->getattr(0) or die "Cannot read terminal modes: $!\n";
    my $raw=POSIX::Termios->new;
    $raw->getattr(0);
    $raw->setiflag($raw->getiflag & ~(POSIX::BRKINT()|POSIX::ICRNL()|POSIX::INPCK()|POSIX::ISTRIP()|POSIX::IXON()));
    $raw->setoflag($raw->getoflag & ~POSIX::OPOST());
    $raw->setlflag($raw->getlflag & ~(POSIX::ECHO()|POSIX::ICANON()|POSIX::IEXTEN()|POSIX::ISIG()));
    $raw->setcc(POSIX::VMIN(),1);
    $raw->setcc(POSIX::VTIME(),0);
    $raw->setattr(0,POSIX::TCSANOW()) or die "Cannot enter raw mode: $!\n";
    return sub { $saved->setattr(0,POSIX::TCSANOW()) };
}
1;

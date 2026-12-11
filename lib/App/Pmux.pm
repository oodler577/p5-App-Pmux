package App::Pmux;
use 5.010;
use strict;
use warnings;
use Cwd qw(getcwd);
use File::Spec;
use File::Basename qw(dirname);
use Fcntl qw(:flock);
use Time::HiRes qw(time sleep);
use Errno qw(EINTR);
use App::Pmux::Config ();
use App::Pmux::Server ();

our $VERSION='0.01_01';
our $MAX_FRAME=32*1024*1024;

my $HELP=<<'HELP';
App::Pmux
  pmux [-f file] [new-session [-d] [-s name] [command]]
  pmux list-sessions
  pmux attach [-d] [-t session]
  pmux capture-pane -p -S - [-t session:window.pane]
  pmux --version

Ctrl-b | splits right. Ctrl-b - splits below. Ctrl-b d detaches.
Ctrl-b T titles a pane. Ctrl-b , renames a window.
Ctrl-b [ opens pane history. Ctrl-b ] pastes the last copied text.
HELP

sub frame { return pack('N', length($_[0])+1).$_[1].$_[0] }
sub pop_frame {
    my ($in)=@_;
    return unless length($$in)>=4;
    my $length=unpack('N',substr($$in,0,4));
    die "Invalid pmux message length\n" if !$length || $length>$MAX_FRAME;
    return if length($$in)<4+$length;
    return (substr($$in,4,1),substr(substr($$in,0,4+$length,''),5));
}
sub write_all {
    my ($fh,$bytes)=@_;
    while (length $bytes) {
        my $n=syswrite($fh,$bytes);
        next if !defined($n) && $! == EINTR;
        return unless $n;
        substr($bytes,0,$n,'');
    }
    return 1;
}
sub home {
    return $ENV{USERPROFILE} || $ENV{HOME} if $^O eq 'MSWin32' && ($ENV{USERPROFILE} || $ENV{HOME});
    return $ENV{HOME} || (getpwuid($<))[7] || File::Spec->curdir;
}
sub _endpoint {
    my $base=$ENV{PMUX_TMPDIR} || File::Spec->tmpdir;
    my $dir=File::Spec->catdir($base,"pmux-".$<);
    mkdir($dir,0700) unless -d $dir;
    my @st=lstat $dir;
    die "Unsafe pmux directory $dir\n" unless @st && -d _ && !-l _ && $st[4]==$<
        && !($st[2]&0077);
    return File::Spec->catfile($dir,'default');
}
sub _connect {
    my ($backend,$endpoint,$config,$start)=@_;
    my $socket=$backend->connect_server($endpoint);
    return $socket if $socket || !$start;
    my $lock_path=$endpoint.'.lock';
    open my $lock,'>>',$lock_path or die "Cannot open pmux lock: $!\n";
    flock($lock,LOCK_EX) or die "Cannot lock pmux server: $!\n";
    $socket=$backend->connect_server($endpoint);
    if (!$socket) {
        unlink $endpoint if -S $endpoint;
        my $listener=$backend->listen_server($endpoint) or die "Cannot listen on $endpoint: $!\n";
        chmod 0600,$endpoint;
        $backend->daemonize(sub {
            close $lock;
            eval {
                my $server=App::Pmux::Server->new($backend,$listener,$config);
                $server->serve;
            };
            if ($@) {
                my $reason=$@;
                if (open my $log,'>>',$endpoint.'.log') { print {$log} $reason }
            }
        });
        close $listener;
        $socket=$backend->connect_server($endpoint);
    }
    close $lock;
    return $socket;
}
sub _send {
    my ($backend,$socket,$data)=@_;
    while (length $data) {
        my $n=$backend->write_bytes($socket,$data);
        if (!defined($n) && ($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK})) { sleep .015; next }
        return unless $n;
        substr($data,0,$n,'');
    }
    return 1;
}
sub _client {
    my ($backend,$socket,$args,$size,$attach)=@_;
    my ($width,$height)=@$size;
    my $pid=$ENV{PMUX_PANE} || '';
    my $query=join "\0",$width,$height,$pid,getcwd(),@$args;
    _send($backend,$socket,frame($query,'C')) or die "Failed to send pmux command\n";
    my @read=($socket);
    my ($buffer,$restore,$caught,$status)=('',undef,0,0);
    local $SIG{INT}=local $SIG{TERM}=local $SIG{HUP}=sub { $caught=1 };
    my $ok=eval {
      READ: while (!$caught) {
        my ($ready)=$backend->wait_io(\@read,[],.15);
        for my $fh (@$ready) {
            my $chunk='';
            my $read=$backend->read_bytes($fh,\$chunk);
            next if !defined($read) && ($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK});
            if ($backend->fd($fh)==$backend->fd($socket)) {
                if (!$read) { $status=1 unless $restore; last READ }
                $buffer.=$chunk;
                while (my ($kind,$body)=pop_frame(\$buffer)) {
                    if ($kind eq 'A') {
                        $restore=$backend->raw;
                        push @read,$backend->input_handle;
                        $backend->screen_write("\e[?1049h\e[?25l\e[?7l\e[?2004h");
                    } elsif ($kind eq 'M') {
                        $backend->screen_write($body eq '1' ? "\e[?1002h\e[?1006h" : "\e[?1006l\e[?1002l");
                    } elsif ($kind eq 'F') {
                        $backend->screen_write($body) or last READ;
                    } elsif ($kind eq 'O') {
                        write_all(\*STDOUT,$body) or last READ;
                    } elsif ($kind eq 'B') {
                        $backend->clipboard($body) if $backend->can('clipboard');
                    } elsif ($kind eq 'E') {
                        print STDERR $body;
                        $status=1;
                        last READ;
                    } elsif ($kind eq 'X') { last READ }
                }
            } else {
                last READ unless $read && _send($backend,$socket,frame($chunk,'K'));
            }
        }
        if ($restore) {
            my ($w,$h)=$backend->size;
            if ($w!=$width || $h!=$height) {
                ($width,$height)=($w,$h);
                _send($backend,$socket,frame("$w $h",'R')) or last READ;
            }
        }
      }
      1;
    };
    my $error=$@;
    if ($restore) {
        $backend->screen_write("\e[?1006l\e[?1002l\e[?2004l\e[0m\e[?7h\e[?25h\e[?1049l");
        $restore->();
    }
    die $error unless $ok;
    return $status;
}
sub run {
    my ($class,@args)=@_;
    if (@args && $args[0] =~ /\A(?:-V|--version)\z/) { print "pmux $VERSION (App::Pmux)\n"; return 0 }
    if (@args && $args[0] =~ /\A(?:-h|--help)\z/) { print $HELP; return 0 }
    my $config;
    if (@args && $args[0] eq '-f') {
        shift @args;
        $config=shift @args;
        if (!defined $config) { print STDERR "-f needs a file path\n"; return 1 }
    }
    push @args,'new-session' unless @args;
    my $start=$args[0] =~ /\A(?:new|new-session)\z/;
    my $interactive=!grep { $_ eq '-d' } @args[1..$#args];
    $interactive=1 if $args[0] eq 'attach' || $args[0] eq 'attach-session';
    my $code=eval {
        my $backend;
        if ($^O eq 'MSWin32') { require App::Pmux::Win; $backend='App::Pmux::Win' }
        else {
            require App::Pmux::Unix;
            require IO::Pty;
            IO::Pty->VERSION(1.31);
            $backend='App::Pmux::Unix';
        }
        my $endpoint=$^O eq 'MSWin32' ? $backend->endpoint : _endpoint();
        $config=File::Spec->rel2abs(App::Pmux::Config::expand_home($config,home())) if defined $config;
        my $attach=$interactive && ($start || $args[0] =~ /\Aattach(?:-session)?\z/);
        die "An interactive terminal is required. Use new-session -d to start detached.\n"
            if $attach && !$backend->interactive;
        my $socket=$^O eq 'MSWin32' ? $backend->connect_or_start($endpoint,$config,$start)
            : _connect($backend,$endpoint,$config,$start);
        die "No pmux server is running.\n" unless $socket;
        $backend->binary($socket);
        binmode STDIN;
        binmode STDOUT;
        local $SIG{PIPE}='IGNORE';
        my $result=eval {
            _client($backend,$socket,[$attach ? @args : ('-delegate', @args)],
                [$attach ? $backend->size : (80,24)],$attach);
        };
        my $error=$@;
        $backend->close_handle($socket);
        die $error if $error;
        return $result;
    };
    if (!defined $code) { print STDERR $@; return 1 }
    return $code;
}

1;

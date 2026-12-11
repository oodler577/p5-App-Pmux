package App::Pmux::Win;
use 5.010;
use strict;
use warnings;
use XSLoader ();
use Time::HiRes qw(time sleep);
use Errno qw(EAGAIN EIO);
use Cwd qw(getcwd);

XSLoader::load('App::Pmux',$App::Pmux::VERSION);

sub endpoint {
    my $suffix=$ENV{PMUX_SOCKET_NAME} || 'default';
    die "Invalid PMUX_SOCKET_NAME\n" unless $suffix =~ /\A[a-zA-Z0-9_-]{1,40}\z/;
    return _endpoint().'-'.$suffix;
}
sub fd { return $_[1]{h} }
sub binary { }
sub nonblocking { }
sub close_handle {
    my (undef,$fh)=@_;
    _close(delete $fh->{h}) if $fh->{h} && !$fh->{console};
}
sub accept_handle {
    my (undef,$listen)=@_;
    my $old=$listen->{h};
    return unless _connected($old);
    $listen->{h}=_listen($listen->{name});
    return {h=>$old};
}
sub input_handle { return {h=>-1,console=>1} }
sub interactive { return _interactive() }
sub size {
    my $packed=_size();
    return $packed ? ($packed & 65535, $packed >> 16) : (80,24);
}
sub raw {
    my ($input,$output)=_raw();
    return sub { _restore($input,$output) };
}
sub screen_write { return _display($_[1]) }
sub clipboard { my $text=$_[1]; $text =~ s/\r?\n/\r\n/g; return _clipboard($text) }

sub read_bytes {
    my (undef,$fh,$dest)=@_;
    my $bytes=$fh->{console} ? _input() : _read($fh->{h});
    if (!defined($bytes) && $fh->{pane} && $fh->{ended} && time()>$fh->{ended}+.2) { $bytes='' }
    if (!defined $bytes || ($fh->{console} && !length($bytes))) { $!=EAGAIN; return }
    $$dest=$bytes;
    return length($bytes);
}
sub write_bytes {
    my (undef,$fh,$bytes)=@_;
    my $n=_write($fh->{h},substr($bytes,0,16384));
    if (!$n) { $!=EAGAIN; return }
    if ($n<0) { $!=EIO; return }
    return $n;
}
sub _readable {
    my ($fh)=@_;
    return _input_ready() if $fh->{console};
    return _connected($fh->{h}) if $fh->{name};
    return 1 if _ready($fh->{h});
    if ($fh->{pane} && _finished($fh->{pane})) {
        $fh->{ended} ||= time();
        return time()>$fh->{ended}+.2;
    }
    return 0;
}
sub wait_io {
    my (undef,$read,$write,$timeout)=@_;
    my $until=time()+$timeout;
    my @ready;
    while (1) {
        @ready=grep { _readable($_) } @$read;
        last if @ready || @$write || time()>=$until;
        sleep .012;
    }
    sleep .002 if !@ready && @$write;
    return (\@ready, $write);
}
sub _quote {
    my ($arg)=@_;
    $arg =~ s/(\\*)"/$1$1\\"/g;
    $arg =~ s/(\\+)\z/$1$1/;
    return '"'.$arg.'"';
}
sub _line { return join ' ',map { _quote($_) } @_ }
sub connect_or_start {
    my ($class,$endpoint,$config,$start)=@_;
    my $handle=_connect($endpoint);
    return {h=>$handle} if $handle;
    # A client can arrive just as the previous connection is being accepted.
    # The listener replaces that pipe instance after accepting it.
    my $retry_until=time()+.35;
    while (time()<$retry_until) {
        sleep .015;
        $handle=_connect($endpoint);
        return {h=>$handle} if $handle;
    }
    return unless $start;
    my @include=grep { !ref($_) && $_ ne '.' } @INC;
    my @cmd=($^X,map { ('-I',$_) } @include);
    push @cmd,'-MApp::Pmux','-MApp::Pmux::Win','-e','App::Pmux::Win->server(@ARGV)','--',
        defined($config) ? $config : '';
    _daemon(_line(@cmd),getcwd());
    my $until=time()+6;
    do {
        sleep .035;
        $handle=_connect($endpoint);
        return {h=>$handle} if $handle;
    } while (time()<$until);
    die "The Windows pmux server did not start. Check the ConPTY and Perl requirements.\n";
}
sub server {
    my ($class,$config)=@_;
    my $name=$class->endpoint;
    my $mutex=_mutex($name);
    return unless $mutex;
    my $listener={h=>_listen($name),name=>$name};
    my $server=App::Pmux::Server->new($class,$listener,length($config || '') ? $config : undef);
    $server->serve;
    $class->close_handle($listener);
    _close($mutex);
}
sub spawn {
    my (undef,$options,$w,$h,$cwd,@args)=@_;
    my $shell=$options->{'default-shell'};
    my $command;
    if (@args==1) {
        $command=$shell =~ /cmd(?:\.exe)?\z/i ? _quote($shell).' /d /s /c "'.$args[0].'"'
            : _line($shell,'-Command',$args[0]);
    } else { $command=_line(@args ? @args : ($shell)) }
    my ($ptr,$read,$write,$pid)=_spawn($command,$cwd,$w,$h);
    return {ptr=>$ptr,fh=>{h=>$read,pane=>$ptr},write_fh=>{h=>$write},pid=>$pid};
}
sub resize { return _resize($_[1]{ptr},$_[2],$_[3]) }
sub stop { return _stop($_[1]{ptr}) }
1;

use 5.010;
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Cwd qw(abs_path);
use Time::HiRes qw(time sleep);

plan skip_all=>'native Windows interactive console test' unless $^O eq 'MSWin32';
plan skip_all=>'Set PMUX_TEST_PVIM to the Pvim script' unless $ENV{PMUX_TEST_PVIM};
require App::Pmux;
require App::Pmux::Win;
my $win='App::Pmux::Win';
local $ENV{PMUX_SOCKET_NAME}='editor-'.$$.'-'.int(rand(1000000));
my $cwd=tempdir(CLEANUP=>1);
my $root=abs_path('.');
my @command=($^X,"-I$root/blib/lib","-I$root/blib/arch","$root/script/pmux");
my $pvim=abs_path($ENV{PMUX_TEST_PVIM});
my $finished;
END { App::Pmux->run('kill-server') if $win && !$finished }

sub send_keys {
    my ($outer,$bytes)=@_;
    my $end=time()+5;
    while (length($bytes) && time()<$end) {
        my $n=$win->write_bytes($outer->{write_fh},$bytes);
        if ($n) { substr($bytes,0,$n,'') }
        else { sleep .01 }
    }
    die "Could not send test keys\n" if length $bytes;
}
sub screen_contains {
    my ($outer,$pattern)=@_;
    my $end=time()+9;
    while (time()<$end) {
        my $count=$win->read_bytes($outer->{fh},\my $chunk);
        last if defined($count) && !$count;
        $outer->{text}.=$chunk if $count;
        return 1 if ($outer->{text} || '') =~ $pattern;
        sleep .025 unless $count;
    }
    diag 'Console tail: '.substr($outer->{text} || '',-550);
    return 0;
}
sub file_exists {
    my ($file)=@_;
    my $end=time()+6;
    sleep .04 until -f $file || time()>$end;
    return -f $file;
}
my $options={'default-shell'=>$ENV{COMSPEC} || 'cmd.exe'};
my $outer=$win->spawn($options,100,29,$cwd,@command,'new','-s','windows');
ok(screen_contains($outer,qr/\[windows\]/),'attach pmux under an outer Windows pseudoconsole');
send_keys($outer,"\"$^X\" \"$pvim\" --no-splash \"notes.txt\"\r");
$outer->{text}='';
ok(screen_contains($outer,qr/notes\.txt/),'unmodified Pvim starts from a native pane shell');
send_keys($outer,"iWin-PTY editor proof\e");
ok(screen_contains($outer,qr/Win-PTY editor proof/),'Pvim receives interactive Console API keys');
send_keys($outer,"\x02d");
my $deadline=time()+5;
sleep .04 until App::Pmux::Win::_finished($outer->{ptr}) || time()>$deadline;
ok(App::Pmux::Win::_finished($outer->{ptr}),'detaching closes the original client');
$win->stop($outer);
my $next=$win->spawn($options,100,29,$cwd,@command,'attach','-t','windows');
ok(screen_contains($next,qr/Win-PTY editor proof/),'new console sees unsaved Pvim text');
send_keys($next,":wq\r");
my $target=File::Spec->catfile($cwd,'notes.txt');
ok(file_exists($target),'Pvim writes and returns to the Windows shell');
if (open my $file,'<',$target) {
    binmode $file;
    local $/;
    like(<$file>,qr/\AWin-PTY editor proof\r?\n\z/,'file has the selected edit and a line ending');
    close $file;
} else { fail('file has the selected edit and a line ending') }
send_keys($next,"\x02d");
$deadline=time()+5;
sleep .04 until App::Pmux::Win::_finished($next->{ptr}) || time()>$deadline;
ok(App::Pmux::Win::_finished($next->{ptr}),'new client detaches');
$win->stop($next);
is(App::Pmux->run('kill-server'),0,'Windows server shuts down');
$finished=1;
done_testing;

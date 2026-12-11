use 5.010;
use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use Cwd qw(abs_path);
use IO::Select;
use POSIX qw(WNOHANG);
use Time::HiRes qw(time sleep);

plan skip_all=>'Unix integration' if $^O eq 'MSWin32';
require App::Pmux::Unix;
plan skip_all=>'IO::Pty 1.31 required' unless eval { require IO::Pty; IO::Pty->VERSION(1.31); 1 };
my $root=tempdir(CLEANUP=>1);
local $ENV{PMUX_TMPDIR}=$root;
local $ENV{SHELL}='/bin/sh';
local $ENV{PS1}='PMUX-SHELL> ';
local $ENV{TERM}='xterm-256color';
my $dist=abs_path('.');
my @pmux=($^X,"-I$dist/blib/lib","-I$dist/blib/arch","-I$dist/lib","$dist/script/pmux");
my $finished;
END { system(@pmux,'kill-server') if !$finished && $root && -S File::Spec->catfile($root,'pmux-'.$<,'default') }
sub cli {
    open my $run,'-|',@pmux,@_ or die $!;
    local $/;
    my $result=<$run>;
    close $run or die "pmux @_ failed ($?)\n";
    return defined($result) ? $result : '';
}
sub client {
    my (@args)=@_;
    return App::Pmux::Unix->spawn({'default-terminal'=>'xterm-256color'},80,24,$root,@pmux,@args);
}
sub drain_screen {
    my ($child,$duration)=@_;
    my $until=time()+$duration;
    my $select=IO::Select->new($child->{fh});
    while (time()<$until) {
        my $remaining=$until-time();
        my ($fh)=$select->can_read($remaining>0?$remaining:0);
        last unless $fh;
        my $n=sysread($fh,my $bytes,65536);
        last unless $n;
        $child->{screen}.=$bytes;
    }
}
sub observe {
    my ($child,$pattern)=@_;
    my $end=time()+8;
    while (time()<$end) {
        drain_screen($child,.06);
        return 1 if $child->{screen} && $child->{screen}=~$pattern;
    }
    diag 'Tail of screen: '.substr($child->{screen} || '',-450);
    return 0;
}
sub send_keys {
    my ($child,$keys)=@_;
    drain_screen($child,.04);
    my $n=syswrite($child->{fh},$keys);
    die "Failed to write test keys: $!" unless defined($n) && $n==length($keys);
    drain_screen($child,.16);
}
sub await_exit {
    my ($child)=@_;
    my $end=time()+5;
    while (time()<$end) {
        drain_screen($child,.04);
        my $exited=waitpid($child->{pid},WNOHANG);
        if ($exited==$child->{pid}) {
            my $status=$?;
            close $child->{fh};
            return $status==0;
        }
        sleep .015;
    }
    App::Pmux::Unix->stop($child);
    return 0;
}
my $config="$root/.pmux.conf";
open my $cf,'>',$config or die $!;
print {$cf} <<'PROFILE';
unbind l
bind-key C-r last-window
unbind %
bind r source-file ~/.tmux.conf
set -g default-terminal "screen-256color"
set -g history-limit 1000
set -g status-bg black
set -g status-fg white
set -g status-left '#[fg=magenta](#S) ^b #Osdf[default]'
set -g status-right '#[fg=yellow]#(cut -d " " -f 1-3 /proc/loadavg)#[default] #[fg=blue]%H:%M#[default]'
PROFILE
close $cf;
my $original=client('-f',$config,'new','-s','work');
ok(observe($original,qr/PMUX-SHELL/),'interactive shell in a pane');
send_keys($original,"\x02|\x02-");
my $ready=0;
for (1..30) {
    my $panes=cli('list-panes','-F','#{pane_id}');
    if ($panes eq "%0\n%1\n%2\n") { $ready=1; last }
    drain_screen($original,.04);
}
ok($ready,'both prefix splits create a nested layout');
send_keys($original,"\x02Tbuild log\r");
sleep .2;
like(cli('list-panes','-F','#{pane_title}'),qr/build log/,'pane title through prompt');
send_keys($original,"\x02c");
sleep .2;
send_keys($original,"\x02\x12");
sleep .2;
is(cli('display-message','-p','#{window_index}'),"0\n",'Ctrl-b Ctrl-r selects last active window');

send_keys($original,"i=1; while [ \$i -le 1200 ]; do printf 'build-line-%04d\\n' \"\$i\"; i=\$((i+1)); done\r");
my $output='';
for (1..50) {
    $output=cli('capture-pane','-p','-S','-','-t','work:0.2');
    last if $output =~ /build-line-1200/;
    drain_screen($original,.1);
}
like($output,qr/build-line-1200/,'capture includes newest output from target pane');
like($output,qr/build-line-0500/,'capture includes output above the visible screen');
unlike($output,qr/build-line-0001\n/,'old output has rolled out of history');
unlike(cli('capture-pane','-p','-S','-','-t','work:0.0'),qr/build-line-1200/,'history stays in its originating pane');
cli('capture-pane','-S','-','-t','work:0.2','-b','export');
cli('save-buffer','-b','export',"$root/export.txt");
open my $saved,'<',"$root/export.txt" or die $!;
{ local $/; is(<$saved>,$output,'named buffer export preserves capture bytes') }
close $saved;

# Start in the lower-right pane, then drag past its left border. The
# neighboring pane must not contribute text to the pmux buffer.
send_keys($original,"\e[<64;45;17M\e[<0;45;17M\e[<32;35;19M\e[<0;35;19m");
my $selection='';
for (1..25) {
    $selection=cli('show-buffer');
    last if $selection ne $output;
    drain_screen($original,.04);
}
like($selection,qr/build-line-/, 'mouse drag copies output above the pane');
unlike($selection,qr/PMUX-SHELL/, 'crossing the divider keeps the copy in one pane');


SKIP: {
    skip 'Set PMUX_TEST_PVIM to a pinned Pvim executable for editor integration',10 unless $ENV{PMUX_TEST_PVIM};
    sleep .2;
    cli('select-pane','-t','work:0.0');
    my $path=$ENV{PMUX_TEST_PVIM};
    $path =~ s/'/'"'"'/g;
    send_keys($original,"'$path' --no-splash 'notes file.txt'\r");
    ok(observe($original,qr/notes file\.txt/),'unmodified Pvim started in pane shell');
    send_keys($original,"iunsaved across detach\e");
    ok(observe($original,qr/unsaved across detach/),'typed in Pvim');
    send_keys($original,"\x02d");
    ok(await_exit($original),'detached client exits successfully');
    $original=client('attach','-t','work');
    ok(observe($original,qr/unsaved across detach/),'reattach restores the unsaved editor');
    send_keys($original,":wq\r");
    my $until=time()+4;
    sleep .04 until -e "$root/notes file.txt" || time()>$until;
    if (open my $file,'<',"$root/notes file.txt") {
        is(<$file>,"unsaved across detach\n",'Pvim saves the expected bytes');
        close $file;
    } else { fail('Pvim saves the expected bytes') }

    $original->{screen}='';
    send_keys($original,"printf 'PIPE\\055INPUT\\n' | '$path' -\r");
    ok(observe($original,qr/PIPE-INPUT/),'Pvim reads a shell pipeline in a pane');
    send_keys($original,"A edited\e");
    ok(observe($original,qr/PIPE-INPUT edited/),'interactive keyboard survives stdin import');
    send_keys($original,"\x1a");
    ok(observe($original,qr/stopped|suspended/i),'Ctrl-Z stops Pvim in the pane shell');
    send_keys($original,"fg\r:w piped.txt\r:q\r");
    $until=time()+4;
    sleep .04 until -e "$root/piped.txt" || time()>$until;
    if (open my $import,'<',"$root/piped.txt") {
        is(<$import>,"PIPE-INPUT edited\n",'fg resumes the edited, piped buffer');
        close $import;
    } else { fail('fg resumes the edited, piped buffer') }
    $original->{screen}='';
    send_keys($original,"printf 'SHELL-IS-USABLE\\n'\r");
    ok(observe($original,qr/SHELL-IS-USABLE/),'pane shell remains usable after Pvim quits');
}
my $pid=cli('display-message','-p','-t','work:0.2','#{pane_pid}');
send_keys($original,"\x02d");
ok(await_exit($original),'detach returns cleanly');
my $reattach=client('attach','-t','work');
ok(observe($reattach,qr/build-line-1200/),'reattach redraws the saved layout');
is(cli('display-message','-p','-t','work:0.2','#{pane_pid}'),$pid,'same child process');
send_keys($reattach,"\x02d");
ok(await_exit($reattach),'reattached client detaches cleanly');
cli('kill-server');
$finished=1;
done_testing;

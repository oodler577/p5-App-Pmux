use 5.010;
use strict;
use warnings;
use Test::More;
use App::Pmux::Config;
my @rows=App::Pmux::Config::commands(<<'CONF');
# comment
unbind %
bind | split-window -h; bind - split-window -v
set -g status-right '#[fg=yellow]#(echo "A; B")#[default] %H:%M'
if-shell false { bind bad kill-session; bind nope kill-server }; bind r source-file ~/.tmux.conf
set -g history-limit \
1000
CONF
is_deeply($rows[1][1],['bind','|','split-window','-h'],'pipe key');
is_deeply($rows[2][1],['bind','-','split-window','-v'],'separator ends a command');
is($rows[3][1][3],'#[fg=yellow]#(echo "A; B")#[default] %H:%M','quote protects status text');
is($rows[4][1][0],'if-shell','unsupported group stays whole');
is_deeply($rows[5][1],['bind','r','source-file','~/.tmux.conf'],'parser continues past group');
is($rows[6][1][3],'1000','continuation');
done_testing;

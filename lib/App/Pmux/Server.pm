package App::Pmux::Server;
use 5.010;
use strict;
use warnings;
use POSIX qw(WNOHANG strftime);
use Time::HiRes qw(time);
use File::Spec;
use Encode qw(encode decode);
use Errno qw(EAGAIN EWOULDBLOCK EINTR EIO);
use App::Pmux::Config ();
use App::Pmux::Screen ();

my %ALIAS=qw(new new-session ls list-sessions attach attach-session detach detach-client
    splitw split-window neww new-window last last-window next next-window
    prev previous-window selectp select-pane selectw select-window renamew rename-window
    rename rename-session lsp list-panes lsw list-windows killp kill-pane
    killw kill-window capturep capture-pane source source-file set set-option
    bind bind-key unbind unbind-key saveb save-buffer pasteb paste-buffer);
my %OPTIONS=(
    prefix=>'C-b', mouse=>'on', 'history-limit'=>2000, 'default-terminal'=>'screen',
    'status-left'=>'[#S]', 'status-right'=>'%H:%M', 'status-bg'=>'black', 'status-fg'=>'white',
    'status-interval'=>15, 'status-left-length'=>30, 'status-right-length'=>40, status=>'on',
    'base-index'=>0, 'pane-base-index'=>0, 'allow-set-title'=>'on',
);
my %ARG=(
    'new-session'=>'-s -n -c -x -y', 'attach-session'=>'-t',
    'new-window'=>'-t -n -c', 'split-window'=>'-t -c', 'rename-session'=>'-t',
    'rename-window'=>'-t', 'select-window'=>'-t', 'last-window'=>'-t',
    'next-window'=>'-t', 'previous-window'=>'-t', 'select-pane'=>'-t -T',
    'list-panes'=>'-t -F', 'list-windows'=>'-t -F', 'list-sessions'=>'-F',
    'kill-session'=>'-t', 'kill-pane'=>'-t', 'kill-window'=>'-t', 'detach-client'=>'-t',
    'capture-pane'=>'-t -S -E -b', 'copy-mode'=>'-t', 'save-buffer'=>'-b',
    'paste-buffer'=>'-t -b', 'show-buffer'=>'-b', 'delete-buffer'=>'-b', 'display-message'=>'-t',
);
my %BOOL=(
    'new-session'=>'-d', 'attach-session'=>'-d', 'new-window'=>'-d', 'split-window'=>'-d -h -v',
    'select-pane'=>'-L -R -U -D', 'capture-pane'=>'-p -J', 'copy-mode'=>'-u',
    'display-message'=>'-p',
);

sub new {
    my ($class,$backend,$listener,$config)=@_;
    my $s=bless { backend=>$backend, listener=>$listener, clients=>{}, panes=>{},
        sessions=>{}, buffers=>{}, next_pane=>0, next_window=>0, next_session=>0,
        options=>{%OPTIONS,'default-shell'=>$^O eq 'MSWin32' ? ($ENV{COMSPEC} || 'cmd.exe') : ($ENV{SHELL} || '/bin/sh')}, idle=>time()+6,
        bindings=>{}, dirty=>1, loading=>{} },$class;
    my %defaults=(
        'C-b'=>['send-prefix'], '|'=>['split-window','-h'], '-'=>['split-window','-v'],
        '%'=>['split-window','-h'], '"'=>['split-window','-v'],
        c=>['new-window'], n=>['next-window'], p=>['previous-window'], l=>['last-window'],
        o=>['select-pane','-t',':.+'], q=>['_pane-labels'], x=>['kill-pane'],
        T=>['_prompt','Pane title','select-pane','-T'], ','=>['_prompt','Window name','rename-window'],
        '$'=>['_prompt','Session name','rename-session'], d=>['detach-client'],
        ':'=>['_prompt',':'], '['=>['copy-mode'], 'PageUp'=>['copy-mode','-u'], ']'=>['paste-buffer'],
        Left=>['select-pane','-L'], Right=>['select-pane','-R'], Up=>['select-pane','-U'], Down=>['select-pane','-D'],
    );
    $defaults{$_}=['select-window','-t',":$_"] for 0..9;
    $s->{bindings}=\%defaults;
    $s->{backend}->nonblocking($listener);
    my $home=App::Pmux::home();
    my $path=defined($config) ? $config : File::Spec->catfile($home,'.pmux.conf');
    eval { $s->_source($path) if defined($config) || -e $path };
    $s->{startup_error}=$@;
    return $s;
}
sub _source {
    my ($s,$path)=@_;
    die "source-file needs a path\n" unless defined $path;
    $path=App::Pmux::Config::expand_home($path,App::Pmux::home());
    $path=File::Spec->rel2abs($path);
    die "$path: recursive source-file\n" if $s->{loading}{$path};
    local $s->{loading}{$path}=1;
    open my $file,'<',$path or die "Cannot read $path: $!\n";
    local $/;
    my $source=<$file>;
    close $file;
    my @commands=eval { App::Pmux::Config::commands($source || '') };
    die "$path: $@" if $@;
    for my $line (@commands) {
        eval { $s->command({},1,@{$line->[1]}) };
        die "$path:$line->[0]: $@" if $@;
    }
}
sub _flags {
    my ($name,@args)=@_;
    my %has=map { $_=>1 } split / /,$ARG{$name} || '';
    my %bool=map { $_=>1 } split / /,$BOOL{$name} || '';
    my %flags;
    while (@args && $args[0] =~ /^-./) {
        my $arg=shift @args;
        last if $arg eq '--';
        for my $letter (split //,substr($arg,1)) {
            my $key="-$letter";
            if ($has{$key}) {
                die "$name: $key needs an argument\n" unless @args;
                $flags{$key}=shift @args;
            } elsif ($bool{$key}) { $flags{$key}=1 }
            else { die "$name: unsupported flag $key\n" }
        }
    }
    return (\%flags,@args);
}
sub _safe_name {
    my ($value)=@_;
    die "Name must be nonempty and must not contain : or .\n"
        unless defined($value) && length($value) && $value !~ /[.:\x00-\x1f\x7f]/;
    return $value;
}
sub _list_tree {
    my ($node)=@_;
    return $node->{pane} if exists $node->{pane};
    return (_list_tree($node->{first}),_list_tree($node->{second}));
}
sub _walk {
    my ($node,$x,$y,$w,$h,$out)=@_;
    if (exists $node->{pane}) { $out->{$node->{pane}}=[$x,$y,$w,$h]; return }
    if ($node->{axis} eq 'h') {
        my $half=int($w/2);
        _walk($node->{first},$x,$y,$half,$h,$out);
        _walk($node->{second},$x+$half+1,$y,$w-$half-1,$h,$out);
    } else {
        my $half=int($h/2);
        _walk($node->{first},$x,$y,$w,$half,$out);
        _walk($node->{second},$x,$y+$half+1,$w,$h-$half-1,$out);
    }
}
sub _tree_layout {
    my ($window,$tree)=@_;
    my %rects;
    _walk($tree,0,0,$window->{width},$window->{height},\%rects);
    return \%rects;
}
sub _relayout {
    my ($s,$window,$rects)=@_;
    $window->{rects}=$rects;
    for my $id (keys %$rects) {
        my ($w,$h)=@{$rects->{$id}}[2,3];
        my $pane=$s->{panes}{$id};
        next if $pane->{screen}{width}==$w && $pane->{screen}{height}==$h;
        $pane->{screen}->resize($w,$h);
        $s->{backend}->resize($pane,$w,$h);
    }
}
sub _replace {
    my ($node,$id,$replacement)=@_;
    return $node->{pane}==$id ? $replacement : $node if exists $node->{pane};
    my $first=_replace($node->{first},$id,$replacement);
    my $second=_replace($node->{second},$id,$replacement);
    return $second unless $first;
    return $first unless $second;
    return {axis=>$node->{axis},first=>$first,second=>$second};
}
sub _spawn {
    my ($s,$session,$window,$id,$w,$h,$cwd,@command)=@_;
    local $ENV{PMUX_PANE}='%'.$id;
    @command=($s->{options}{'default-shell'},'-c',$command[0]) if @command==1 && $^O ne 'MSWin32';
    my $pane=$s->{backend}->spawn($s->{options},$w,$h,$cwd,@command);
    $pane->{screen}=App::Pmux::Screen->new($w,$h,$s->{options}{'history-limit'});
    $pane->{screen}{lock_title}=$s->{options}{'allow-set-title'} eq 'off';
    $pane->{title_set}=0;
    @{$pane}{qw(id session window cwd input)}=($id,$session,$window,$cwd,'');
    $s->{panes}{$id}=$pane;
    return $pane;
}
sub _new_window {
    my ($s,$session,$config,$cwd,@command)=@_;
    my $index=$s->{options}{'base-index'};
    $index++ while exists $session->{windows}{$index};
    my $id=$s->{next_pane}++;
    my $w={ id=>$s->{next_window}++,index=>$index,name=>defined($config->{'-n'}) ? _safe_name($config->{'-n'}) : 'shell',
        tree=>{pane=>$id},active=>$id,width=>$session->{width},height=>$session->{height} };
    my $rects=_tree_layout($w,$w->{tree});
    $s->_spawn($session,$w,$id,@{$rects->{$id}}[2,3],$cwd,@command);
    $w->{rects}=$rects;
    $session->{windows}{$index}=$w;
    _focus_window($session,$index) unless $config->{'-d'} && defined($session->{current});
    return $w;
}
sub _focus_window {
    my ($session,$index)=@_;
    return if defined($session->{current}) && $session->{current}==$index;
    $session->{last}=$session->{current};
    $session->{current}=$index;
}
sub _focus_pane {
    my ($window,$id)=@_;
    return if $window->{active}==$id;
    $window->{last}=$window->{active};
    $window->{active}=$id;
}
sub _target {
    my ($s,$client,$target)=@_;
    if (defined($target) && $target =~ /^%([0-9]+)\z/) {
        my $p=$s->{panes}{$1} or die "Unknown pane $target\n";
        return ($p->{session},$p->{window},$p);
    }
    my ($session_name,$window_name,$pane_name);
    if (defined $target) {
        if ($target =~ /^([^:]*):([^.]*)?(?:\.(.*))?\z/) { ($session_name,$window_name,$pane_name)=($1,$2,$3) }
        elsif (exists $s->{sessions}{$target}) { $session_name=$target }
        elsif ($client->{session}) { $window_name=$target }
        else { die "Unknown target $target\n" }
    }
    my $session=$session_name ? $s->{sessions}{$session_name} : $client->{session};
    if (!$session && $client->{origin} && $s->{panes}{$client->{origin}-1}) {
        $session=$s->{panes}{$client->{origin}-1}{session};
    }
    if (!$session && !$session_name) {
        ($session)=sort { $b->{id}<=>$a->{id} } values %{$s->{sessions}};
    }
    die "No matching session\n" unless $session;
    my $w;
    if (defined($window_name) && length($window_name)) {
        $w=$session->{windows}{$window_name} if $window_name =~ /^\d+\z/;
        ($w)=grep { $_->{name} eq $window_name } values %{$session->{windows}} unless $w;
    } elsif (!defined($target) && $client->{origin} && $s->{panes}{$client->{origin}-1}
        && $s->{panes}{$client->{origin}-1}{session} == $session && !$client->{session}) {
        $w=$s->{panes}{$client->{origin}-1}{window};
    } else { $w=$session->{windows}{$session->{current}} }
    die "No matching window\n" unless $w;
    my $id=$w->{active};
    my @ids=_list_tree($w->{tree});
    if (defined($pane_name) && length($pane_name)) {
        if ($pane_name eq '+') {
            my ($i)=grep { $ids[$_]==$id } 0..$#ids;
            $id=$ids[($i+1)%@ids];
        } elsif ($pane_name =~ /^\d+\z/ && $pane_name >= $s->{options}{'pane-base-index'}) {
            $id=$ids[$pane_name-$s->{options}{'pane-base-index'}];
        } else { undef $id }
    } elsif (!defined($target) && !$client->{session} && $client->{origin}
        && exists $w->{rects}{$client->{origin}-1}) { $id=$client->{origin}-1 }
    die "No matching pane\n" unless defined $id;
    return ($session,$w,$s->{panes}{$id});
}
sub _queue {
    my ($client,$kind,$data)=@_;
    $client->{out}.=App::Pmux::frame($data,$kind);
}
sub _detach {
    my ($s,$c)=@_;
    if ($c->{session} && $c->{session}{client} && $c->{session}{client}==$c) {
        delete $c->{session}{client};
    }
    delete @{$c}{qw(session copy prompt)};
    _queue($c,'X','');
    $c->{close}=1;
}
sub _attach {
    my ($s,$c,$session,$takeover)=@_;
    if ($session->{client}) {
        die "Session is attached. Use attach -d to take over.\n" unless $takeover;
        $s->_detach($session->{client});
    }
    $c->{session}=$session;
    $session->{client}=$c;
    _queue($c,'A','');
    _queue($c,'M',$s->{options}{mouse} eq 'on' ? '1' : '0');
}
sub _drop_pane {
    my ($s,$pane)=@_;
    my ($session,$w,$id)=@{$pane}{qw(session window id)};
    delete $s->{panes}{$id};
    $s->{backend}->stop($pane);
    my $tree=_replace($w->{tree},$id,undef);
    if ($tree) {
        $w->{tree}=$tree;
        my @remaining=_list_tree($tree);
        if ($w->{active}==$id) {
            $w->{active}=defined($w->{last}) && (grep { $_==$w->{last} } @remaining)
                ? $w->{last} : $remaining[0];
        }
        delete $w->{last} if defined($w->{last}) && $w->{last}==$id;
        $s->_relayout($w,_tree_layout($w,$tree));
    } else {
        delete $session->{windows}{$w->{index}};
        my @remaining=sort { $a<=>$b } keys %{$session->{windows}};
        if (!@remaining) {
            $s->_detach($session->{client}) if $session->{client};
            delete $s->{sessions}{$session->{name}};
        } elsif ($session->{current}==$w->{index}) {
            $session->{current}=defined($session->{last}) && exists($session->{windows}{$session->{last}})
                ? $session->{last} : $remaining[0];
        }
        delete $session->{last} if defined($session->{last}) && $session->{last}==$w->{index};
    }
    $s->{dirty}=1;
}

sub _format {
    my ($text,$session,$w,$pane,$index)=@_;
    my %fields=(session_name=>$session->{name}, session_id=>'$'.$session->{id},
        window_name=>$w->{name},window_index=>$w->{index},window_id=>'@'.$w->{id},
        pane_id=>'%'.$pane->{id},pane_title=>$pane->{screen}{title},pane_index=>$index,
        pane_pid=>$pane->{pid},pane_width=>$pane->{screen}{width},pane_height=>$pane->{screen}{height},
        pane_active=>$pane->{id}==$w->{active} ? 1 : 0,
        history_size=>scalar(@{$pane->{screen}{history}}));
    my %short=qw(S session_name W window_name I window_index T pane_title P pane_index D pane_id);
    $text =~ s/\#(?:\{([^}]+)\}|([SWITPD]))/defined($1) ? (defined($fields{$1}) ? $fields{$1} : '') : $fields{$short{$2}}/ge;
    return $text;
}
sub _pane_index {
    my ($s,$w,$id)=@_;
    my @ids=_list_tree($w->{tree});
    my ($index)=grep { $ids[$_]==$id } 0..$#ids;
    return $s->{options}{'pane-base-index'}+($index || 0);
}
sub _set {
    my ($s,@args)=@_;
    shift @args if @args && ($args[0] eq '-g' || $args[0] eq '-wg' || $args[0] eq '-gw');
    my ($key,$value)=@args;
    return unless defined($key) && exists($s->{options}{$key});
    die "$key requires a value\n" unless defined $value;
    if ($key =~ /^(?:history-limit|status-interval|status-(?:left|right)-length|(?:pane-)?base-index)\z/) {
        die "$key requires a nonnegative integer below 100001\n" unless $value =~ /^\d{1,6}\z/ && $value<=100000;
    }
    if ($key =~ /^(?:mouse|status|allow-set-title)\z/) {
        die "$key must be on or off\n" unless $value eq 'on' || $value eq 'off';
    }
    $s->{options}{$key}=$value;
    if ($key eq 'mouse') { _queue($_,'M',$value eq 'on' ? '1' : '0') for grep { $_->{session} } values %{$s->{clients}} }
    if ($key eq 'allow-set-title') { $_->{screen}{lock_title}=($value eq 'off') for values %{$s->{panes}} }
    $s->{dirty}=1;
}
sub command {
    my ($s,$client,$config,$name,@args)=@_;
    return '' unless defined $name;
    $name=$ALIAS{$name} if exists $ALIAS{$name};
    if ($name eq 'source-file') { $s->_source(@args); return '' }
    if ($name eq 'set-option') { $s->_set(@args); return '' }
    if ($name eq 'bind-key' || $name eq 'unbind-key') {
        if (@args && $args[0] eq '-T') {
            shift @args;
            return '' if !@args || shift(@args) ne 'prefix';
        }
        return '' if @args && $args[0] =~ /^-[a-z]/;
        my $key=shift @args;
        die "$name requires a key\n" unless defined $key;
        if ($name eq 'bind-key') { die "bind-key requires a command\n" unless @args; $s->{bindings}{$key}=\@args }
        else { delete $s->{bindings}{$key} }
        return '';
    }
    my %configure=map { $_=>1 } qw(new-session new-window split-window rename-session rename-window select-window select-pane);
    return '' if $config && !$configure{$name};
    die "Unsupported command: $name\n" unless exists $ARG{$name} || $name =~ /\A(?:send-prefix|kill-server|_prompt|_pane-labels)\z/;
    my ($f,@rest)=_flags($name,@args);
    my $cwd=App::Pmux::Config::expand_home($f->{'-c'} || $client->{cwd} || App::Pmux::home(),App::Pmux::home());
    $cwd=File::Spec->rel2abs($cwd,$client->{cwd} || App::Pmux::home());
    if ($name eq 'new-session') {
        die $s->{startup_error} if $s->{startup_error};
        my $id=$s->{next_session}++;
        my $title=_safe_name(defined($f->{'-s'}) ? $f->{'-s'} : "$id");
        die "Session already exists: $title\n" if exists $s->{sessions}{$title};
        my ($w,$h)=map { defined($_) && /^\d{1,4}\z/ ? 0+$_ : 0 }
            ($f->{'-x'} || $client->{width} || 80, $f->{'-y'} || $client->{height} || 24);
        die "Window size must be 12–500 columns by 5–200 rows\n" unless $w>=12 && $w<=500 && $h>=5 && $h<=200;
        $h-- if $s->{options}{status} eq 'on';
        my $session={id=>$id,name=>$title,windows=>{},width=>$w,height=>$h};
        $s->_new_window($session,$f,$cwd,@rest);
        $s->{sessions}{$title}=$session;
        $s->_attach($client,$session,0) unless $f->{'-d'} || $config;
        $s->{dirty}=1;
        return '';
    }
    if ($name eq 'list-sessions') {
        die "No pmux sessions\n" unless keys %{$s->{sessions}};
        return join '',map {
            my $session=$_;
            my $w=$session->{windows}{$session->{current}};
            defined($f->{'-F'}) ? _format($f->{'-F'},$session,$w,$s->{panes}{$w->{active}},0)."\n"
                : "$session->{name}: ".scalar(keys %{$session->{windows}})." windows".($session->{client}?' (attached)':'')."\n"
        } sort { $a->{id}<=>$b->{id} } values %{$s->{sessions}};
    }
    if ($name eq 'kill-server') {
        $s->_drop_pane($_) for values %{$s->{panes}};
        $s->{idle}=time();
        return '';
    }
    if ($name eq 'save-buffer' || $name eq 'show-buffer' || $name eq 'delete-buffer') {
        my $key=$f->{'-b'} || $s->{last_buffer} || '';
        my $text=$s->{buffers}{$key};
        die "No pmux buffer\n" unless defined $text;
        return $text if $name eq 'show-buffer';
        if ($name eq 'delete-buffer') { delete $s->{buffers}{$key}; return '' }
        die "save-buffer needs a filename\n" unless @rest==1;
        my $path=File::Spec->rel2abs($rest[0],$client->{cwd} || App::Pmux::home());
        open my $out,'>',$path or die "Cannot write $path: $!\n";
        binmode $out;
        print {$out} $text or die "Cannot write $path: $!\n";
        close $out or die "Cannot close $path: $!\n";
        return '';
    }
    my ($session,$w,$pane)=$s->_target($client,$f->{'-t'});
    $s->{dirty}=1;
    if ($name eq 'attach-session') { $s->_attach($client,$session,$f->{'-d'}) }
    elsif ($name eq 'detach-client') { $s->_detach($session->{client}) if $session->{client} }
    elsif ($name eq 'kill-session') {
        $s->_drop_pane($_) for grep { $_->{session}==$session } values %{$s->{panes}};
    } elsif ($name eq 'kill-window') {
        $s->_drop_pane($_) for grep { $_->{window}==$w } values %{$s->{panes}};
    } elsif ($name eq 'kill-pane') { $s->_drop_pane($pane) }
    elsif ($name eq 'new-window') { $s->_new_window($session,$f,$cwd,@rest) }
    elsif ($name eq 'split-window') {
        my $id=$s->{next_pane}++;
        my $tree=_replace($w->{tree},$pane->{id},{axis=>$f->{'-h'}?'h':'v',first=>{pane=>$pane->{id}},second=>{pane=>$id}});
        my $rects=_tree_layout($w,$tree);
        for my $rect (values %$rects) { die "Pane is too small to split\n" if $rect->[2]<12 || $rect->[3]<4 }
        $s->_spawn($session,$w,$id,@{$rects->{$id}}[2,3],$f->{'-c'} ? $cwd : $pane->{cwd},@rest);
        $w->{tree}=$tree;
        $s->_relayout($w,$rects);
        _focus_pane($w,$id) unless $f->{'-d'};
    } elsif ($name eq 'last-window') {
        _focus_window($session,$session->{last}) if defined $session->{last};
    } elsif ($name eq 'next-window' || $name eq 'previous-window') {
        my @all=sort { $a<=>$b } keys %{$session->{windows}};
        my ($i)=grep { $all[$_]==$session->{current} } 0..$#all;
        _focus_window($session,$all[($i+($name eq 'next-window'?1:-1))%@all]);
    } elsif ($name eq 'select-window') { _focus_window($session,$w->{index}) }
    elsif ($name eq 'rename-session') {
        my $title=_safe_name($rest[0]);
        if ($title ne $session->{name}) {
            die "Session already exists: $title\n" if exists $s->{sessions}{$title};
            delete $s->{sessions}{$session->{name}};
            $s->{sessions}{$title}=$session;
            $session->{name}=$title;
        }
    } elsif ($name eq 'rename-window') { $w->{name}=_safe_name($rest[0]) }
    elsif ($name eq 'select-pane') {
        if (defined $f->{'-T'}) {
            my $title=$f->{'-T'};
            $title =~ s/[\x00-\x1f\x7f]//g;
            $pane->{screen}{title}=decode('UTF-8',$title);
        } else {
            my ($direction)=grep { $f->{$_} } qw(-L -R -U -D);
            my $id=$direction ? _neighbor($w,$direction) : $pane->{id};
            _focus_pane($w,$id) if defined $id;
        }
    } elsif ($name eq 'list-windows') {
        return join '', map {
            my $entry=$session->{windows}{$_};
            my $active=$s->{panes}{$entry->{active}};
            defined($f->{'-F'}) ? _format($f->{'-F'},$session,$entry,$active,$s->_pane_index($entry,$active->{id}))."\n"
                : "$entry->{index}: $entry->{name}".($entry==$w?'*':'')."\n"
        } sort { $a<=>$b } keys %{$session->{windows}};
    } elsif ($name eq 'list-panes') {
        return encode('UTF-8',join '',map {
            my $p=$s->{panes}{$_};
            my $i=$s->_pane_index($w,$_);
            my $format=$f->{'-F'} || '#{pane_index}: [#{pane_width}x#{pane_height}] #{pane_id} "#{pane_title}"';
            _format($format,$session,$w,$p,$i)."\n"
        } _list_tree($w->{tree}));
    } elsif ($name eq 'capture-pane') {
        for my $k ('-S','-E') {
            die "Invalid line number\n" if defined($f->{$k}) && $f->{$k} !~ /\A(?:-|-?\d{1,8})\z/;
        }
        my $out=$pane->{screen}->capture(@{$f}{qw(-S -E -J)});
        return $out if $f->{'-p'};
        $s->_buffer($f->{'-b'},$out);
    } elsif ($name eq 'copy-mode') { $s->_copy_mode($client,$pane,$f->{'-u'}) }
    elsif ($name eq 'paste-buffer') {
        my $key=$f->{'-b'} || $s->{last_buffer} || '';
        die "No pmux buffer\n" unless exists $s->{buffers}{$key};
        my $out=$s->{buffers}{$key};
        $out =~ s/\r?\n/\r/g;
        $out="\e[200~".$out."\e[201~" if $pane->{screen}{modes}{2004};
        $pane->{input}.=$out;
    } elsif ($name eq 'send-prefix') { $pane->{input}.=_key_bytes($s->{options}{prefix}) }
    elsif ($name eq 'display-message') {
        my $message=_format(join(' ',@rest),$session,$w,$pane,$s->_pane_index($w,$pane->{id}));
        return encode('UTF-8',$message."\n") if $f->{'-p'} || !$client->{session};
        $client->{message}=$message;
    } elsif ($name eq '_prompt') {
        my $label=shift @rest;
        $client->{prompt}={label=>$label,command=>\@rest,text=>''};
    } elsif ($name eq '_pane-labels') {
        $client->{message}=join '  ',map { $s->_pane_index($w,$_).'=%'.$_ } _list_tree($w->{tree});
    }
    return '';
}
sub _neighbor {
    my ($w,$direction)=@_;
    my ($x,$y,$width,$height)=@{$w->{rects}{$w->{active}}};
    my ($best,$distance);
    for my $id (sort { $a<=>$b } keys %{$w->{rects}}) {
        next if $id==$w->{active};
        my ($nx,$ny,$nw,$nh)=@{$w->{rects}{$id}};
        my $gap;
        if ($direction eq '-L' || $direction eq '-R') {
            next if $ny >= $y+$height || $ny+$nh <= $y;
            $gap=$direction eq '-L' ? $x-$nx-$nw : $nx-$x-$width;
        } else {
            next if $nx >= $x+$width || $nx+$nw <= $x;
            $gap=$direction eq '-U' ? $y-$ny-$nh : $ny-$y-$height;
        }
        next if $gap<0;
        ($best,$distance)=($id,$gap) if !defined($distance) || $gap<$distance;
    }
    return $best;
}

sub _buffer {
    my ($s,$name,$text)=@_;
    $name='buffer'.($s->{next_buffer}++ || 0) unless defined $name;
    $s->{buffers}{$name}=$text;
    $s->{last_buffer}=$name;
    @{$s->{buffer_order}}=grep { $_ ne $name } @{$s->{buffer_order} || []};
    push @{$s->{buffer_order}},$name;
    while (@{$s->{buffer_order}}>20) { delete $s->{buffers}{shift @{$s->{buffer_order}}} }
}
sub _copy_mode {
    my ($s,$c,$pane,$page)=@_;
    die "copy-mode requires an attached client\n" unless $c->{session};
    my ($rows,$history)=$pane->{screen}->snapshot;
    my $height=$pane->{screen}{height};
    my $g=$pane->{screen}->grid;
    my $copy={pane=>$pane->{id},rows=>$rows,offset=>$history,max=>$history,
        y=>$history+$g->{y},x=>$g->{x},width=>$pane->{screen}{width},height=>$height};
    $c->{copy}=$copy;
    if ($page) { $copy->{offset}=_clamp($history-$height,0,$history); $copy->{y}=$copy->{offset} }
    return $copy;
}
sub _clamp { return $_[0]<$_[1] ? $_[1] : $_[0]>$_[2] ? $_[2] : $_[0] }
sub _range {
    my ($copy)=@_;
    return unless $copy->{anchor};
    my @bounds=($copy->{anchor},[$copy->{y},$copy->{x}]);
    return sort { $a->[0]<=>$b->[0] || $a->[1]<=>$b->[1] } @bounds;
}
sub _copy_text {
    my ($s,$c)=@_;
    my $copy=$c->{copy};
    my ($start,$end)=_range($copy);
    return unless $start;
    my $text='';
    for my $y ($start->[0]..$end->[0]) {
        my $row=$copy->{rows}[$y];
        my $limit=$y==$end->[0] ? $end->[1] : $copy->{width}-1;
        $text.=App::Pmux::Screen::row_text($row,$y==$start->[0]?$start->[1]:0,$limit,1);
        $text.="\n" if $y<$end->[0] && !$row->{wrapped};
    }
    my $bytes=encode('UTF-8',$text);
    $s->_buffer(undef,$bytes);
    _queue($c,'B',$bytes);
    delete $c->{copy};
}
sub _copy_key {
    my ($s,$c,$key)=@_;
    my $v=$c->{copy};
    if ($key eq 'q' || $key eq 'Escape') { delete $c->{copy}; return }
    if ($key eq ' ' || $key eq 'C-Space') { $v->{anchor}=[$v->{y},$v->{x}]; return }
    if ($key eq 'Enter' || $key eq 'M-w') { $s->_copy_text($c); return }
    my %delta=(Up=>-1,k=>-1,Down=>1,j=>1,PageUp=>-$v->{height},PageDown=>$v->{height});
    if (exists $delta{$key}) { $v->{y}+=$delta{$key} }
    elsif ($key eq 'g' || $key eq 'Home' || $key eq 'M-<') { $v->{y}=0 }
    elsif ($key eq 'G' || $key eq 'End' || $key eq 'M->') { $v->{y}=$#{$v->{rows}} }
    elsif ($key eq 'Left' || $key eq 'h') { $v->{x}-- }
    elsif ($key eq 'Right' || $key eq 'l') { $v->{x}++ }
    $v->{y}=_clamp($v->{y},0,$#{$v->{rows}});
    $v->{x}=_clamp($v->{x},0,$v->{width}-1);
    $v->{offset}=$v->{y} if $v->{y}<$v->{offset};
    $v->{offset}=$v->{y}-$v->{height}+1 if $v->{y}>=$v->{offset}+$v->{height};
}
sub _scroll_view {
    my ($copy,$steps)=@_;
    $copy->{offset}=_clamp($copy->{offset}+$steps,0,$copy->{max});
    $copy->{y}=_clamp($copy->{y},$copy->{offset},$copy->{offset}+$copy->{height}-1);
}
sub _mouse {
    my ($s,$c,$w,$code,$x,$y,$end,$raw)=@_;
    return unless $s->{options}{mouse} eq 'on' || $c->{copy};
    $x--; $y--;
    my $copy=$c->{copy};
    my $rects=$w->{rects};
    my ($id)=grep {
        my ($rx,$ry,$rw,$rh)=@{$rects->{$_}};
        $x >= $rx && $x < $rx+$rw && $y >= $ry && $y < $ry+$rh
    } keys %$rects;
    my $pane=defined($id) ? $s->{panes}{$id} : undef;
    if (!$copy && $pane) {
        my $m=$pane->{screen}{modes};
        if ($m->{1000} || $m->{1002} || $m->{1003}) {
            # Translate the outer SGR coordinates for mouse-aware applications.
            my ($rx,$ry)=@{$rects->{$id}};
            my ($px,$py)=($x-$rx+1,$y-$ry+1);
            if ($m->{1006}) { $pane->{input}.="\e[<$code;$px;$py$end" }
            elsif ($px<=223 && $py<=223) {
                my $legacy=$end eq 'm' ? 3+($code&28) : $code;
                $pane->{input}.="\e[M".pack('C3',$legacy+32,$px+32,$py+32);
            }
            return;
        }
    }
    if ($code & 64) {
        return unless $pane || $copy;
        return if $copy && !$copy->{drag} && (!defined($id) || $copy->{pane}!=$id);
        $copy ||= $s->_copy_mode($c,$pane,0);
        _scroll_view($copy,$code&1 ? 3:-3);
        return;
    }
    if ($copy && $copy->{drag}) {
        my $rect=$rects->{$copy->{pane}} or return;
        my ($rx,$ry,$rw,$rh)=@$rect;
        $copy->{x}=_clamp($x-$rx,0,$rw-1);
        $copy->{edge}=$y<=$ry ? -1 : $y>=$ry+$rh-1 ? 1 : 0;
        $copy->{y}=$copy->{offset}+_clamp($y-$ry,0,$rh-1);
        if ($end eq 'm') {
            if (delete $copy->{moved}) { $s->_copy_text($c) }
            else { delete $c->{copy} }
        } else { $copy->{moved}=1 }
        return;
    }
    return if !$pane || $end eq 'm' || ($code&35);
    _focus_pane($w,$id);
    $copy=$s->_copy_mode($c,$pane,0) unless $copy && $copy->{pane}==$id;
    my ($rx,$ry)=@{$rects->{$id}};
    $copy->{x}=$x-$rx;
    $copy->{y}=$copy->{offset}+$y-$ry;
    $copy->{anchor}=[$copy->{y},$copy->{x}];
    $copy->{drag}=1;
}
my %SEQUENCES=(
    "\e[A"=>'Up',"\e[B"=>'Down',"\e[C"=>'Right',"\e[D"=>'Left',
    "\eOA"=>'Up',"\eOB"=>'Down',"\eOC"=>'Right',"\eOD"=>'Left',
    "\e[5~"=>'PageUp',"\e[6~"=>'PageDown',"\e[H"=>'Home',"\e[F"=>'End',
    "\e[1~"=>'Home',"\e[4~"=>'End',"\e[200~"=>'paste-start',"\e[201~"=>'paste-end',
);
my %APP_ARROW=(Up=>"\eOA",Down=>"\eOB",Left=>"\eOD",Right=>"\eOC");
sub _key_name {
    my ($raw)=@_;
    return $SEQUENCES{$raw} if exists $SEQUENCES{$raw};
    return 'Enter' if $raw eq "\r" || $raw eq "\n";
    return 'Escape' if $raw eq "\e";
    return 'Backspace' if $raw eq "\x7f" || $raw eq "\b";
    return 'C-Space' if $raw eq "\0";
    return 'C-'.chr(ord($raw)+96) if length($raw)==1 && ord($raw)>=1 && ord($raw)<=26;
    return 'M-'.substr($raw,1) if $raw =~ /^\e[^\x00-\x1f]\z/;
    return $raw;
}
sub _key_bytes {
    my ($key)=@_;
    return chr(ord($1)-96) if $key =~ /^C-([a-z])\z/;
    return "\0" if $key eq 'C-Space';
    return $key;
}
sub _ui_command {
    my ($s,$c,@args)=@_;
    eval {
        my $result=$s->command($c,0,@args);
        $c->{message}=decode('UTF-8',$result) if length($result);
    };
    $c->{message}="$@" if $@;
}
sub _input {
    my ($s,$c,$flush)=@_;
    while (length $c->{keys} && $c->{session}) {
        my (undef,$w,$pane)=$s->_target($c,undef);
        if ($c->{paste}) {
            my $end=index($c->{keys},"\e[201~");
            if ($end>=0) {
                $pane->{input}.=substr($c->{keys},0,$end,'');
                substr($c->{keys},0,6,'');
                $pane->{input}.="\e[201~" if $c->{paste}==2;
                delete $c->{paste};
                next;
            }
            $pane->{input}.=substr($c->{keys},0,length($c->{keys})-5,'') if length($c->{keys})>5;
            last;
        }
        my $raw;
        if ($c->{keys} =~ /\A\e\[<([0-9]+);([0-9]+);([0-9]+)([Mm])/) {
            my ($code,$x,$y,$end)=($1,$2,$3,$4);
            $raw=substr($c->{keys},0,length($&),'');
            $s->_mouse($c,$w,$code,$x,$y,$end,$raw);
            $s->{dirty}=1;
            next;
        }
        if ($c->{keys} =~ /\A(\e\[[0-?]*[ -\/]*[@-~]|\eO[A-Za-z]|\e[^\x00-\x1f\x7f\[O])/) {
            $raw=substr($c->{keys},0,length($1),'');
        } elsif (!$flush && length($c->{keys})<48 && $c->{keys} =~ /\A\e(?:[\[<O0-9;?]*)\z/) {
            $c->{escape_at}=time()+.035;
            last;
        } else { $raw=substr($c->{keys},0,1,'') }
        my $key=_key_name($raw);
        $s->{dirty}=1;
        if ($c->{prompt}) {
            my $prompt=$c->{prompt};
            if ($key eq 'Escape' || $key eq 'C-c') { delete $c->{prompt} }
            elsif ($key eq 'Backspace') {
                $prompt->{text}=~s/[\x00-\x7f\xc0-\xff][\x80-\xbf]*\z//;
            } elsif ($key eq 'Enter') {
                delete $c->{prompt};
                if (@{$prompt->{command}}) {
                    $s->_ui_command($c,@{$prompt->{command}},$prompt->{text});
                } else {
                    eval {
                        for my $line (App::Pmux::Config::commands($prompt->{text})) {
                            $s->_ui_command($c,@{$line->[1]});
                        }
                    };
                    $c->{message}=$@ if $@;
                }
            } elsif ($raw !~ /[\x00-\x1f\x7f]/) { $prompt->{text}.=$raw }
            next;
        }
        if ($c->{prefix}) {
            delete $c->{prefix};
            if ($key eq $s->{options}{prefix}) { $key='C-b' }
            my $binding=$s->{bindings}{$key};
            $s->_ui_command($c,@$binding) if $binding;
            next;
        }
        if ($key eq $s->{options}{prefix}) { $c->{prefix}=1; next }
        if ($c->{copy}) { $s->_copy_key($c,$key); next }
        if ($key eq 'paste-start') {
            $c->{paste}=$pane->{screen}{modes}{2004} ? 2 : 1;
            $pane->{input}.=$raw if $c->{paste}==2;
        } elsif ($pane->{screen}{modes}{1} && exists $APP_ARROW{$key}) {
            $pane->{input}.=$APP_ARROW{$key};
        } else { $pane->{input}.=$raw }
    }
}

my %COLOR=(black=>0,red=>1,green=>2,yellow=>3,blue=>4,magenta=>5,cyan=>6,white=>7);
sub _color {
    my ($value,$foreground)=@_;
    return "\e[".(($foreground ? 30:40)+$COLOR{$value})."m" if exists $COLOR{$value};
    return '';
}
sub _style {
    my ($format,$base)=@_;
    return $base if $format eq 'default';
    return _color($2,$1 eq 'fg') if $format =~ /\A(fg|bg)=([a-z]+)\z/;
    return '';
}
sub _safe_display {
    my ($text)=@_;
    $text=~s/[\x00-\x1f\x7f-\x9f]/ /g;
    return $text;
}
sub _status_part {
    my ($template,$session,$w,$pane,$limit,$base)=@_;
    $template=~s/#\([^)]*\)//g;
    $template=_format($template,$session,$w,$pane,0);
    $template=~s/%H:%M/strftime('%H:%M',localtime)/ge;
    $template=_safe_display($template);
    my ($out,$cols)=('',0);
    while ($cols<$limit && length $template) {
        if ($template =~ s/\A#\[([^]]*)\]//) { $out.=_style($1,$base); next }
        my $ch=substr($template,0,1,'');
        my $span=App::Pmux::Screen::width_of($ch);
        last if $cols+$span>$limit;
        $out.=$ch; $cols+=$span;
    }
    return ($out,$cols);
}
sub _render {
    my ($s,$c)=@_;
    my ($session,$w,$active)=$s->_target($c,undef);
    my ($width,$height)=@{$c}{qw(width height)};
    my $copy=$c->{copy};
    if ($copy && !exists $w->{rects}{$copy->{pane}}) { delete $c->{copy}; undef $copy }
    my @lines=map { [map { [' ', '',1] } 1..$width] } 1..$height;
    my $status=$s->{options}{status} eq 'on' || $c->{prompt} || $c->{message};
    my $last_row=$height-($status?1:0);
    my $draw_w=$w->{width}<$width ? $w->{width}:$width;
    my $draw_h=$w->{height}<$last_row ? $w->{height}:$last_row;
    for my $y (0..$draw_h-1) {
        $lines[$y]=[map { $_<$draw_w ? ['+', "\e[90m",1] : [' ','',1] } 0..$width-1];
    }
    my ($start,$end)=$copy ? _range($copy) : ();
    for my $id (keys %{$w->{rects}}) {
        my ($x,$y,$pw,$ph)=@{$w->{rects}{$id}};
        next if $x>=$draw_w || $y>=$draw_h;
        my $pane=$s->{panes}{$id};
        my $view=$copy && $copy->{pane}==$id ? $copy : undef;
        my $rows=$view ? $view->{rows} : $pane->{screen}->grid->{rows};
        my $origin=$view ? $view->{offset} : 0;
        for my $iy (0.._clamp($ph-1,0,$draw_h-$y-1)) {
            my $iy_screen=$iy+$origin;
            my $r=$rows->[$iy_screen];
            for my $ix (0.._clamp($pw-1,0,$draw_w-$x-1)) {
                my $cell=$r && $r->{cells}[$ix];
                $cell=undef if $cell && $cell->[2]==2 && ($x+$ix+1 >= $draw_w || $ix+1 >= $pw);
                my $selection=$view && $start && $iy_screen >= $start->[0] && $iy_screen <= $end->[0]
                    && ($iy_screen>$start->[0] || $ix>=$start->[1])
                    && ($iy_screen<$end->[0] || $ix<=$end->[1]);
                my $inverse=$selection ? "\e[7m" : '';
                $lines[$y+$iy][$x+$ix]=$cell
                    ? [$cell->[0],$cell->[1].$inverse,$cell->[2]] : [' ',$inverse,1];
            }
        }
    }
    # Keep only changed rows. A repaint after attach starts with an empty cache.
    my $out="\e[?25l";
    my @rendered;
    for my $i (0..$last_row-1) {
        my ($row,$style)=('',undef);
        for my $cell (@{$lines[$i]}) {
            next unless $cell->[2];
            if (!defined($style) || $style ne $cell->[1]) { $style=$cell->[1]; $row.="\e[0m".$style }
            $row.=$cell->[0];
        }
        $rendered[$i]=$row;
    }
    if ($status) {
        my $base="\e[0m"._color($s->{options}{'status-bg'},0)._color($s->{options}{'status-fg'},1);
        if ($c->{prompt} || $c->{message}) {
            my $prompt=$c->{prompt};
            my $msg=$prompt ? $prompt->{label}.' '.decode('UTF-8',$prompt->{text}) : $c->{message};
            $msg=substr(_safe_display($msg),0,$width);
            $rendered[$height-1]=$base.$msg.(' ' x ($width-length($msg)));
        } else {
            my ($left,$l)=_status_part(decode('UTF-8',$s->{options}{'status-left'}),$session,$w,$active,
                _clamp($s->{options}{'status-left-length'},0,$width),$base);
            my ($right,$r)=_status_part(decode('UTF-8',$s->{options}{'status-right'}),$session,$w,$active,
                _clamp($s->{options}{'status-right-length'},0,$width-$l),$base);
            my $windows=' '.join ' ',map {
                my $entry=$session->{windows}{$_};
                $_.':'.decode('UTF-8',$entry->{name}).($entry==$w?'*':'-');
            } sort { $a<=>$b } keys %{$session->{windows}};
            $windows=substr(_safe_display($windows),0,$width-$l-$r);
            $rendered[$height-1]=$base.$left.$base.$windows.(' ' x ($width-$l-$r-length($windows))).$base.$right;
        }
    }
    for my $i (0..$#rendered) {
        my $previous=$c->{paint}[$i];
        $out.="\e[".($i+1).";1H".$rendered[$i] if !defined($previous) || $previous ne $rendered[$i];
    }
    $c->{paint}=\@rendered;
    my ($x,$y)=@{$w->{rects}{$active->{id}}};
    my $grid=$active->{screen}->grid;
    $x+=$grid->{x}; $y+=$grid->{y};
    if ($c->{prompt}) {
        $x=_clamp(length($c->{prompt}{label})+1+length(decode('UTF-8',$c->{prompt}{text})),0,$width-1);
        $y=$height-1;
    }
    if (($c->{prompt} || (!$copy && !$active->{screen}{modes}{hidden}))
        && $x<$width && $y<$height && ($y<$last_row || $c->{prompt})) {
        $out.="\e[0m\e[".($y+1).';'.($x+1)."H\e[?25h";
    }
    _queue($c,'F',encode('UTF-8',$out));
}

sub _request {
    my ($s,$c,$kind,$body)=@_;
    if ($kind eq 'C' && !$c->{started}) {
        $c->{started}=1;
        my ($w,$h,$origin,$cwd,@args)=split /\0/,$body,-1;
        die "Invalid client request\n" unless defined($cwd) && @args;
        die "Invalid client size\n" unless $w =~ /^\d{1,4}\z/ && $h =~ /^\d{1,4}\z/;
        @{$c}{qw(width height cwd)}=(_clamp($w,1,500),_clamp($h,2,200),$cwd);
        $c->{origin}=$1+1 if $origin =~ /^%(\d{1,9})\z/;
        shift @args if @args && $args[0] eq '-delegate';
        my $result=$s->command($c,0,@args);
        if (!$c->{session}) {
            _queue($c,'O',$result) if length($result);
            _queue($c,'X','');
            $c->{close}=1;
        }
        $s->{dirty}=1;
    } elsif ($c->{session} && $kind eq 'K') {
        $c->{keys}.=$body;
        $s->_input($c,0);
    } elsif ($c->{session} && $kind eq 'R' && $body =~ /\A(\d{1,4}) (\d{1,4})\z/) {
        @{$c}{qw(width height)}=(_clamp($1,1,500),_clamp($2,2,200));
        $c->{paint}=[];
        $s->{dirty}=1;
    }
}
sub _disconnect {
    my ($s,$c)=@_;
    $s->_detach($c) if $c->{session};
    delete $s->{clients}{$s->{backend}->fd($c->{fh})};
    $s->{backend}->close_handle($c->{fh});
}
sub serve {
    my ($s)=@_;
    my $backend=$s->{backend};
    local $SIG{PIPE}='IGNORE';
    local $SIG{HUP}='IGNORE';
    local $SIG{INT}='IGNORE';
    my $running=1;
    local $SIG{TERM}=sub { $running=0 };
    my $listener=$s->{listener};
    my $paint_at=0;
    while ($running) {
        my $now=time();
        my @read=($listener);
        my @write;
        my %pane_fds=map { $backend->fd($_->{fh})=>$_ } values %{$s->{panes}};
        for my $c (values %{$s->{clients}}) {
            push @read,($c->{fh}) unless $c->{close};
            push @write,($c->{fh}) if length $c->{out};
        }
        for my $p (values %pane_fds) {
            push @read,($p->{fh});
            push @write,($p->{fh}) if length $p->{input};
        }
        my ($ready,$writable)=$backend->wait_io(\@read,\@write,.035);
        for my $fh (@{$writable || []}) {
            my $fd=$backend->fd($fh);
            my $p=$pane_fds{$fd};
            my $c=$s->{clients}{$fd};
            my $pending=$p ? \$p->{input} : \$c->{out};
            my $handle=$p && $p->{write_fh} ? $p->{write_fh} : $fh;
            my $count=$backend->write_bytes($handle,$$pending);
            if ($count) { substr($$pending,0,$count,'') }
            elsif (!defined($count) && $! != EINTR && $! != EAGAIN && $! != EWOULDBLOCK) {
                if ($c) { $s->_disconnect($c) }
                elsif ($p) { $s->_drop_pane($p); delete $pane_fds{$fd} }
            }
            if ($c && $c->{close} && !length($c->{out}) && defined($backend->fd($fh))) { $s->_disconnect($c) }
        }
        for my $fh (@{$ready || []}) {
            my $fd=$backend->fd($fh);
            next unless defined $fd;
            if ($fd==$backend->fd($listener)) {
                my $connection=$backend->accept_handle($listener);
                if ($connection) {
                    $backend->binary($connection);
                    $backend->nonblocking($connection);
                    $s->{clients}{$backend->fd($connection)}={fh=>$connection,in=>'',out=>'',keys=>'',until=>$now+6};
                }
                next;
            }
            my $bytes='';
            my $count=$backend->read_bytes($fh,\$bytes);
            next if !defined($count) && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR);
            if (my $p=$pane_fds{$fd}) {
                next unless exists $s->{panes}{$p->{id}};
                if (!$count) { $s->_drop_pane($p) }
                else {
                    $p->{input}.=$p->{screen}->feed($bytes);
                    $s->{dirty}=1;
                }
            } elsif (my $c=$s->{clients}{$fd}) {
                if (!$count) { $s->_disconnect($c); next }
                $c->{in}.=$bytes;
                eval {
                    while (my ($kind,$body)=App::Pmux::pop_frame(\$c->{in})) {
                        $s->_request($c,$kind,$body);
                        last if $c->{close};
                    }
                };
                if ($@) { _queue($c,'E',"$@"); $c->{close}=1 }
            }
        }
        if ($^O ne 'MSWin32') { while (waitpid(-1,WNOHANG)>0) {} }
        for my $c (values %{$s->{clients}}) {
            if (!$c->{started} && $c->{until}<$now) { $s->_disconnect($c); next }
            next unless $c->{session};
            if ($c->{escape_at} && $c->{escape_at}<=$now) {
                delete $c->{escape_at};
                $s->_input($c,1);
            }
            my $copy=$c->{copy};
            if ($copy && $copy->{drag} && $copy->{edge} && ($copy->{tick} || 0)<$now) {
                _scroll_view($copy,$copy->{edge});
                $copy->{y}=$copy->{offset}+($copy->{edge}>0?$copy->{height}-1:0);
                $copy->{tick}=$now+.08;
                $s->{dirty}=1;
            }
        }
        if ($s->{dirty} || $now >= $paint_at) {
            for my $c (values %{$s->{clients}}) {
                next unless $c->{session} && length($c->{out})<512*1024;
                $s->_render($c);
            }
            $paint_at=$now+($s->{options}{'status-interval'} || 60);
            $s->{dirty}=0;
        }
        if (keys %{$s->{sessions}}) { $s->{had_session}=1 }
        elsif (!keys %{$s->{clients}} && ($s->{had_session} || $now >= $s->{idle})) { last }
    }
    $s->_drop_pane($_) for values %{$s->{panes}};
}
1;

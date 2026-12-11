package App::Pmux::Screen;
use 5.010;
use strict;
use warnings;
use Encode qw(decode encode FB_QUIET FB_DEFAULT);

sub new {
    my ($class, $width, $height, $limit) = @_;
    my $self = bless { width => $width, height => $height, limit => $limit,
        history => [], pending => '', state => 'ground', args => '',
        title => '', modes => {}, style => '', revision => 0 }, $class;
    $self->{main} = $self->_grid;
    return $self;
}

sub _row { return { cells => [], wrapped => 0 } }
sub _grid {
    my ($s) = @_;
    return { rows => [map { _row() } 1 .. $s->{height}], x => 0, y => 0,
        top => 0, bottom => $s->{height}-1, wrap => 0, saved => [0,0,''] };
}
sub grid { return $_[0]{alt} || $_[0]{main} }
sub _clamp {
    my ($n, $min, $max) = @_;
    return $n < $min ? $min : $n > $max ? $max : $n;
}
sub _history {
    my ($s, $row) = @_;
    return unless $s->{limit};
    push @{$s->{history}}, $row;
    shift @{$s->{history}} if @{$s->{history}} > $s->{limit};
}
sub _scroll {
    my ($s, $g, $n, $down) = @_;
    $n = _clamp($n, 1, $g->{bottom}-$g->{top}+1);
    for (1 .. $n) {
        if ($down) {
            splice @{$g->{rows}}, $g->{bottom}, 1;
            splice @{$g->{rows}}, $g->{top}, 0, _row();
        } else {
            my ($row) = splice @{$g->{rows}}, $g->{top}, 1;
            $s->_history($row) if $g == $s->{main} && !$g->{top}
                && $g->{bottom} == $s->{height}-1;
            splice @{$g->{rows}}, $g->{bottom}, 0, _row();
        }
    }
}
sub _linefeed {
    my ($s, $g) = @_;
    if ($g->{y} == $g->{bottom}) { $s->_scroll($g, 1, 0) }
    elsif ($g->{y} < $s->{height}-1) { $g->{y}++ }
    $g->{wrap} = 0;
}

# Combining marks and common double-width terminal characters. Ambiguous
# characters occupy one column. The screen stores a continuation cell for width 2.
sub width_of {
    my ($char) = @_;
    return 0 if $char =~ /\p{M}/ || $char eq "\x{200D}";
    my $n = ord $char;
    return 2 if ($n >= 0x1100 && $n <= 0x115f) || ($n >= 0x2e80 && $n <= 0xa4cf)
        || ($n >= 0xac00 && $n <= 0xd7a3) || ($n >= 0xf900 && $n <= 0xfaff)
        || ($n >= 0xfe10 && $n <= 0xfe6f) || ($n >= 0xff01 && $n <= 0xff60)
        || ($n >= 0xffe0 && $n <= 0xffe6) || ($n >= 0x1f300 && $n <= 0x1faff)
        || ($n >= 0x20000 && $n <= 0x3fffd);
    return 1;
}
sub _clear_cell {
    my ($cells, $x) = @_;
    my $cell = $cells->[$x] or return;
    $cells->[$x-1] = undef if $x && !$cell->[2];
    $cells->[$x+1] = undef if $cell->[2] == 2;
    $cells->[$x] = undef;
}
sub _print_char {
    my ($s, $char) = @_;
    my $g = $s->grid;
    my $width = width_of($char);
    my $cells = $g->{rows}[$g->{y}]{cells};
    if (!$width) {
        my $x = $g->{wrap} ? $g->{x} : $g->{x}-1;
        $x-- if $x > 0 && $cells->[$x] && !$cells->[$x][2];
        if ($x >= 0 && $cells->[$x]) { $cells->[$x][0] .= $char }
        return;
    }
    if ($g->{wrap} || $g->{x}+$width > $s->{width}) {
        if (!$s->{modes}{nowrap}) {
            $g->{rows}[$g->{y}]{wrapped} = 1;
            $s->_linefeed($g);
            $g->{x} = 0;
        } else {
            $g->{x} = $s->{width}-$width;
        }
        $cells = $g->{rows}[$g->{y}]{cells};
    }
    return if $g->{x} < 0 || $width > $s->{width};
    _clear_cell($cells, $g->{x});
    _clear_cell($cells, $g->{x}+1) if $width == 2;
    $cells->[$g->{x}] = [$char, $s->{style}, $width];
    $cells->[$g->{x}+1] = ['', $s->{style}, 0] if $width == 2;
    $g->{x} += $width;
    if ($g->{x} == $s->{width}) { $g->{x}--; $g->{wrap} = 1 }
}
sub _text {
    my ($s, $flush) = @_;
    return unless length $s->{pending};
    my $source = $s->{pending};
    my $chars = decode('UTF-8', $source, FB_QUIET);
    if (length($source) && ($flush || length($source) > 4
        || $source !~ /\A(?:[\xc2-\xdf]|[\xe0-\xef][\x80-\xbf]?|[\xf0-\xf4][\x80-\xbf]{0,2})\z/)) {
        $chars .= decode('UTF-8', $source, FB_DEFAULT);
        $source = '';
    }
    $s->{pending} = $source;
    $s->_print_char($_) for split //, $chars;
}
sub _erase {
    my ($s, $row, $first, $last) = @_;
    return if $first > $last;
    my $cells = $row->{cells};
    for my $x ($first .. $last) {
        _clear_cell($cells, $x);
        $cells->[$x] = [' ', $s->{style}, 1] if length $s->{style};
    }
    $row->{wrapped} = 0 if $last == $s->{width}-1;
}
sub _save { my ($s,$g)=@_; $g->{saved} = [$g->{x}, $g->{y}, $s->{style}] }
sub _restore {
    my ($s,$g)=@_;
    ($g->{x},$g->{y},$s->{style})=@{$g->{saved}};
    $g->{x} = _clamp($g->{x},0,$s->{width}-1);
    $g->{y} = _clamp($g->{y},0,$s->{height}-1);
    $g->{wrap}=0;
}
sub _sgr {
    my ($s, @args) = @_;
    @args = (0) unless @args;
    # Keep the suffix following the last reset. A zero in a color payload
    # belongs to that color, so walk complete SGR groups.
    for (my $i=0; $i <= $#args; $i++) {
        my $code = $args[$i];
        if ($code == 0) { $s->{style} = ''; next }
        my @part = ($code);
        if (($code == 38 || $code == 48) && $i < $#args) {
            my $len = $args[$i+1] == 5 ? 2 : $args[$i+1] == 2 ? 4 : 0;
            push @part, @args[$i+1 .. $i+$len] if $len && $i+$len <= $#args;
            $i += @part-1;
        }
        $s->{style} .= "\e[" . join(';', @part) . 'm';
        $s->{style} = '' if length $s->{style} > 256;
    }
}
sub _mode {
    my ($s, $on, @args) = @_;
    for my $mode (@args) {
        if ($mode == 47 || $mode == 1047 || $mode == 1049) {
            if ($on && !$s->{alt}) {
                $s->_save($s->{main}) if $mode == 1049;
                $s->{alt} = $s->_grid;
            } elsif (!$on && $s->{alt}) {
                delete $s->{alt};
                $s->_restore($s->{main}) if $mode == 1049;
            }
        } elsif ($mode == 1048) {
            $on ? $s->_save($s->grid) : $s->_restore($s->grid);
        } elsif ($mode == 7) { $s->{modes}{nowrap} = !$on }
        elsif ($mode == 25) { $s->{modes}{hidden} = !$on }
        elsif ($mode == 1 || $mode == 1000 || $mode == 1002 || $mode == 1003
            || $mode == 1006 || $mode == 2004) { $s->{modes}{$mode} = $on }
    }
}
sub _csi {
    my ($s, $end, $arg) = @_;
    return '' unless $arg =~ /\A([?>]?)([0-9;:]*)( ?)[\x20-\x2f]*\z/;
    my ($private, $params) = ($1,$2);
    my @n = map { _clamp(0+($_ || 0),0,100000) } split /[;:]/, $params, -1;
    my $a = $n[0] || 1;
    my $b = $n[1] || 1;
    my $g = $s->grid;
    my ($x,$y) = @{$g}{qw(x y)};
    my ($right,$bottom) = ($s->{width}-1,$s->{height}-1);
    if ($end eq 'h' || $end eq 'l') {
        $s->_mode($end eq 'h', @n) if $private eq '?';
    } elsif ($end eq 'm' && !$private) { $s->_sgr(@n) }
    elsif ($end eq 'n') {
        return "\e[" . ($y+1) . ';' . ($x+1) . 'R' if $a == 6;
        return "\e[0n" if $a == 5;
    } elsif ($end eq 'c') { return $private eq '>' ? "\e[>0;1;0c" : "\e[?1;2c" }
    elsif ($end eq 's') { $s->_save($g) }
    elsif ($end eq 'u') { $s->_restore($g) }
    elsif ($end eq 'r' && !$private) {
        my $last = $n[1] || $s->{height};
        if ($a <= $last && $last <= $s->{height}) { @{$g}{qw(top bottom)} = ($a-1,$last-1) }
        @{$g}{qw(x y wrap)}=(0,0,0);
    } elsif ($end eq 'J') {
        my $mode = $n[0] || 0;
        if ($mode == 3) { @{$s->{history}}=() unless $s->{alt} }
        elsif ($mode == 0 || $mode == 1 || $mode == 2) {
            for my $row (($mode == 0 ? $y : 0) .. $bottom) {
                last if $mode == 1 && $row > $y;
                $s->_erase($g->{rows}[$row], $row == $y && $mode == 0 ? $x : 0,
                    $row == $y && $mode == 1 ? $x : $right);
            }
        }
    } elsif ($end eq 'K') {
        my $mode = $n[0] || 0;
        $s->_erase($g->{rows}[$y], $mode == 0 ? $x : 0, $mode == 1 ? $x : $right);
    } elsif ($end eq 'X') { $s->_erase($g->{rows}[$y],$x,_clamp($x+$a-1,$x,$right)) }
    elsif ($end eq 'S' || $end eq 'T') { $s->_scroll($g,$a,$end eq 'T') }
    elsif ($end eq 'L' || $end eq 'M') {
        if ($y >= $g->{top} && $y <= $g->{bottom}) {
            my $top = $g->{top};
            $g->{top} = $y;
            $s->_scroll($g,$a,$end eq 'L');
            $g->{top} = $top;
        }
    } elsif ($end eq '@' || $end eq 'P') {
        my $cells=$g->{rows}[$y]{cells};
        $#$cells=$right;
        $a=_clamp($a,1,$right-$x+1);
        if ($end eq '@') { splice @$cells,$x,0,(undef) x $a; $#$cells=$right }
        else { splice @$cells,$x,$a }
    } elsif ($end =~ /[ABCDEFGHf`ade]/) {
        if ($end eq 'H' || $end eq 'f') { ($y,$x)=($a-1,$b-1) }
        elsif ($end eq 'G' || $end eq '`') { $x=$a-1 }
        elsif ($end eq 'd') { $y=$a-1 }
        elsif ($end eq 'E' || $end eq 'F') { $x=0; $y += $end eq 'E' ? $a : -$a }
        elsif ($end eq 'A') { $y-=$a }
        elsif ($end eq 'B' || $end eq 'e') { $y+=$a }
        elsif ($end eq 'C' || $end eq 'a') { $x+=$a }
        elsif ($end eq 'D') { $x-=$a }
        @{$g}{qw(x y wrap)}=(_clamp($x,0,$right),_clamp($y,0,$bottom),0);
    }
    return '';
}
sub _osc {
    my ($s) = @_;
    if ($s->{args} =~ /\A[02];([^\x00-\x1f\x7f]*)\z/ && !$s->{lock_title}) {
        my $title = $1;
        $s->{title} = decode('UTF-8', $title);
    }
}
sub feed {
    my ($s, $bytes) = @_;
    my $reply = '';
    while (length $bytes) {
        if ($s->{state} eq 'ground' && $bytes =~ s/\A([^\x00-\x1f\x7f]+)//) {
            $s->{pending} .= $1;
            $s->_text(0);
            next;
        }
        my $ch = substr($bytes,0,1,'');
        my $state = $s->{state};
        my $g = $s->grid;
        if ($state eq 'ground') {
            $s->_text(1);
            if ($ch eq "\e") { $s->{state}='escape' }
            elsif ($ch eq "\r") { @{$g}{qw(x wrap)}=(0,0) }
            elsif ($ch eq "\n" || $ch eq "\x0b" || $ch eq "\x0c") { $s->_linefeed($g) }
            elsif ($ch eq "\b") { $g->{x}-- if $g->{x}; $g->{wrap}=0 }
            elsif ($ch eq "\t") { $g->{x}=_clamp(($g->{x}+8)&~7,0,$s->{width}-1); $g->{wrap}=0 }
        } elsif ($state eq 'escape') {
            $s->{state}='ground';
            if ($ch eq '[') { $s->{state}='csi'; $s->{args}='' }
            elsif ($ch eq ']') { $s->{state}='osc'; $s->{args}='' }
            elsif ($ch eq 'P' || $ch eq '_' || $ch eq '^' || $ch eq 'X') { $s->{state}='string' }
            elsif ($ch =~ /[\x20-\x2f]/) { $s->{state}='intermediate' }
            elsif ($ch eq '7') { $s->_save($g) }
            elsif ($ch eq '8') { $s->_restore($g) }
            elsif ($ch eq 'D' || $ch eq 'E') { $s->_linefeed($g); $g->{x}=0 if $ch eq 'E' }
            elsif ($ch eq 'M') {
                if ($g->{y} == $g->{top}) { $s->_scroll($g,1,1) }
                elsif ($g->{y}) { $g->{y}-- }
            } elsif ($ch eq 'c') { delete $s->{alt}; $s->{main}=$s->_grid; $s->{modes}={}; $s->{style}='' }
        } elsif ($state eq 'csi') {
            if ($ch =~ /[\x40-\x7e]/) {
                $reply .= $s->_csi($ch,$s->{args});
                $s->{state}='ground';
            } elsif ($ch eq "\e") { $s->{state}='escape' }
            elsif (length $s->{args}<1024) { $s->{args}.=$ch }
        } elsif ($state eq 'intermediate') {
            $s->{state}='ground' if $ch !~ /[\x20-\x2f]/;
        } elsif ($state eq 'osc' || $state eq 'string') {
            if ($ch eq "\a" && $state eq 'osc') { $s->_osc; $s->{state}='ground' }
            elsif ($ch eq "\e") { $s->{state}=$state.'_end' }
            elsif ($state eq 'osc' && length($s->{args})<4096) { $s->{args}.=$ch }
        } elsif ($state eq 'osc_end' || $state eq 'string_end') {
            $s->_osc if $state eq 'osc_end' && $ch eq '\\';
            $s->{state}='ground';
        }
    }
    $s->{revision}++;
    return $reply;
}
sub resize {
    my ($s,$width,$height)=@_;
    for my $g (grep { $_ } $s->{main},$s->{alt}) {
        while (@{$g->{rows}} > $height) {
            if ($g->{y} >= $height) {
                my $row=shift @{$g->{rows}};
                $s->_history($row) if $g == $s->{main};
                $g->{y}--;
            } else { pop @{$g->{rows}} }
        }
        push @{$g->{rows}}, _row() while @{$g->{rows}} < $height;
        for my $row (@{$g->{rows}}) {
            my $cells=$row->{cells};
            if (@$cells > $width) {
                $cells->[$width-1]=undef if $cells->[$width-1] && $cells->[$width-1][2]==2;
                $#$cells=$width-1;
            }
        }
        @{$g}{qw(x y top bottom wrap)}=(_clamp($g->{x},0,$width-1),
            _clamp($g->{y},0,$height-1),0,$height-1,0);
    }
    @{$s}{qw(width height)}=($width,$height);
    $s->{revision}++;
}
sub snapshot {
    my ($s)=@_;
    my @rows = $s->{alt} ? () : @{$s->{history}};
    my $history=@rows;
    push @rows, map {
        { wrapped=>$_->{wrapped}, cells=>[map { $_ ? [@$_] : undef } @{$_->{cells}}] }
    } @{$s->grid->{rows}};
    return (\@rows,$history);
}
sub row_text {
    my ($row,$first,$last,$trim)=@_;
    return '' if $last < $first;
    my $cells=$row->{cells};
    $last=$#$cells if $trim && $last>$#$cells;
    $first-- if $first && $cells->[$first] && !$cells->[$first][2];
    my $text=join '', map { $cells->[$_] ? $cells->[$_][0] : ' ' } $first..$last;
    $text =~ s/ +\z// if $trim;
    return $text;
}
sub capture {
    my ($s,$start,$end,$join)=@_;
    # tmux captures the primary screen by default, even in an alternate screen.
    my @rows=(@{$s->{history}}, @{$s->{main}{rows}});
    my $history=@{$s->{history}};
    my $last=$#rows;
    $start = !defined($start) ? $history : $start eq '-' ? 0 : _clamp($history+$start,0,$last);
    $end = !defined($end) || $end eq '-' ? $last : _clamp($history+$end,0,$last);
    ($start,$end)=($end,$start) if $start>$end;
    my $value='';
    for my $i ($start..$end) {
        $value.=row_text($rows[$i],0,$#{$rows[$i]{cells}},!$join || !$rows[$i]{wrapped});
        $value.="\n" unless $join && $rows[$i]{wrapped} && $i<$end;
    }
    return encode('UTF-8',$value);
}

1;

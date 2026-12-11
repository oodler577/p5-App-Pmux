package App::Pmux::Config;
use 5.010;
use strict;
use warnings;
use File::Spec;

sub commands {
    my ($text) = @_;
    my (@out,@words,$word,$quote,$depth,$line,$start,$active);
    ($word,$quote,$depth,$line,$start,$active)=('','',0,1,1,0);
    while (length $text) {
        my $ch=substr($text,0,1,'');
        if ($ch eq "\\" && $quote ne "'") {
            die "Unterminated escape at line $line\n" unless length $text;
            my $next=substr($text,0,1,'');
            if ($next eq "\n") { $line++; next }
            $word.=$next; $active=1; next;
        }
        if ($quote) {
            if ($ch eq $quote) { $quote=''; next }
            $word.=$ch; $line++ if $ch eq "\n"; next;
        }
        if ($ch eq "'" || $ch eq '"') { $quote=$ch; $active=1; next }
        if ($ch eq '#' && !$active) { $text =~ s/\A[^\n]*//; next }
        if ($ch eq '{' && !$active) { $depth++; $word.=$ch; $active=1; next }
        if ($ch eq '}' && !$active && $depth) { $depth--; $word.=$ch; $active=1; next }
        if ($ch =~ /\s/ || $ch eq ';') {
            if ($active) { push @words,$word; $word=''; $active=0 }
            if (($ch eq "\n" || $ch eq ';') && !$depth) {
                push @out, [$start,[@words]] if @words;
                @words=(); $start=$line+($ch eq "\n");
            }
            $line++ if $ch eq "\n";
            next;
        }
        $word.=$ch; $active=1;
    }
    die "Unterminated quote or group at line $line\n" if $quote || $depth;
    push @words,$word if $active;
    push @out,[$start,\@words] if @words;
    # Format conditionals are outside this subset. Skip all branches and
    # preserve the source line numbers of commands after the matching endif.
    my @independent;
    my $conditional=0;
    for my $entry (@out) {
        my ($line,$args)=@$entry;
        my $name=$args->[0];
        if ($name eq '%if') { $conditional++; next }
        if ($name eq '%endif') {
            die "Unexpected %endif at line $line\n" unless $conditional;
            $conditional--; next;
        }
        next if $conditional;
        die "Unexpected $name at line $line\n" if $name eq '%else' || $name eq '%elif';
        push @independent,$entry;
    }
    die "Unterminated %if at line $line\n" if $conditional;
    return @independent;
}
sub expand_home {
    my ($path,$home)=@_;
    return $home if $path eq '~';
    if ($path =~ m{^~[/\\](.*)\z}s) { return File::Spec->catfile($home,$1) }
    return $path;
}

1;

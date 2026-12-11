use 5.010;
use strict;
use warnings;
use Config;
use ExtUtils::MakeMaker;

my %native;
if ($^O eq 'MSWin32') {
    die "Build App::Pmux using the GCC toolchain that compiled this Perl.\n"
        unless $Config{gccversion};
    my @version=qx($Config{cc} -dumpfullversion -dumpversion 2>NUL);
    @version=qx($Config{cc} -dumpversion 2>NUL) if $? || !@version;
    my ($actual)=join('',@version)=~/^([\d.]+)/;
    die "Perl records GCC $Config{gccversion}; selected compiler reports ".($actual||'unknown').".\n"
        unless defined($actual) && $Config{gccversion}=~/^\Q$actual\E(?:\s|\z)/;
    %native=(XS=>{'win32/Pmux.xs'=>'Pmux.c'},OBJECT=>'Pmux$(OBJ_EXT)',LIBS=>['-ladvapi32 -luser32']);
} else {
    %native=(XS=>{}, C=>[]);
}
WriteMakefile(
    NAME => 'App::Pmux',
    VERSION_FROM => 'lib/App/Pmux.pm',
    LICENSE => 'perl',
    META_MERGE => { dynamic_config => 1 },
    EXE_FILES => ['script/pmux'],
    PREREQ_PM => $^O eq 'MSWin32' ? {} : { 'IO::Pty' => '1.31' },
    %native,
);

sub MY::postamble {
    return '' unless $^O eq 'MSWin32';
    return <<'RULE';
Pmux.c: win32/Pmux.xs $(XSUBPPDEPS)
	$(XSUBPPRUN) $(XSPROTOARG) $(XSUBPPARGS) $(XSUBPP_EXTRA_ARGS) win32/Pmux.xs > Pmux.xsc
	$(MV) Pmux.xsc Pmux.c
RULE
}

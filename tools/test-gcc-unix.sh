#!/bin/sh
# Run on the target host with the GCC used to build that host's target Perl.
set -eu

checkout=$(pwd)
work=$(mktemp -d /tmp/pmux-ci.XXXXXXXX)
trap 'rm -rf "$work"' EXIT HUP INT TERM
compiler=$1
perl_version=5.42.0

fetch() {
    curl -fL --retry 3 --max-time 100 "$1" -o "$2"
}

echo "Building Perl $perl_version with $compiler on $(uname -srm)"
"$compiler" -dumpfullversion
cd "$work"
fetch "https://www.cpan.org/src/5.0/perl-$perl_version.tar.gz" perl.tar.gz
tar xzf perl.tar.gz
echo "Source extracted"
cd "perl-$perl_version"
sh Configure -des -Dprefix="$work/perl" -Dcc="$compiler" -Dld="$compiler"
make -j2
make install
export PATH="$work/perl/bin:$PATH"
perl -V:version -V:archname -V:cc -V:gccversion

cd "$work"
fetch https://cpan.metacpan.org/authors/id/T/TO/TODDR/IO-Tty-1.31.tar.gz IO-Tty.tar.gz
tar xzf IO-Tty.tar.gz
cd IO-Tty-1.31
perl Makefile.PL
make
make test
make install

cd "$work"
fetch https://raw.githubusercontent.com/oodler577/p5-App-Pvim/f66c743fd13abb30895da620c2ccdac3549e9611/pvim pvim
chmod +x pvim
cd "$checkout"
echo "Testing App::Pmux on $(uname -srm)"
perl Makefile.PL
make
export PMUX_TEST_PVIM="$work/pvim"
if command -v timeout >/dev/null 2>&1; then
    timeout -k 10s 120s prove -bv t
else
    prove -bv t
fi

# Install and run

Use the same Perl to configure, test, install and launch pmux.

```text
perl -V:version -V:archname -V:cc -V:gccversion -V:make
perl Makefile.PL
make
make test
make install
```

On Windows substitute the make program printed by the above command.
Start from the target Strawberry Perl's own portable shell to get its
bundled GCC. App::Pmux builds a small ConPTY extension on Windows. Keep
the XS build with the specific Perl and architecture it was built for.
ConPTY requires Windows 10 version 1809 or later.

Linux, OpenBSD, FreeBSD and macOS use IO::Pty 1.31 from the IO-Tty
distribution. If it needs to be built locally, use the same GCC toolchain
that built the installing Perl. The source tree targets Perl 5.10 syntax.
See [Platform verification](Platform-verification) for the tested builds.

```text
pmux new -s work
pmux list-sessions
pmux attach -t work
```

Inside the first pane, run `pvim notes.txt`. Use **Ctrl-b |** to open a
shell on its right. Press **Ctrl-b -** there to split the right side
again. Use **Ctrl-b o** or the prefix followed by an arrow to change
panes. **Ctrl-b d** detaches. `pmux attach -d -t work` takes over an
existing attachment. After detaching, the server retains the programs,
layout and history until the session ends.

Some other products install executables called `pmux`. In CMD use
`where.exe pmux`. In PowerShell use `Get-Command pmux -All`. On Unix
use `command -v pmux`. The App::Pmux executable identifies itself in
`pmux -V`.

# App::Pmux

`pmux` runs shells and Pvim in independent terminal panes. Detach to leave
your programs running and reattach to the same session later. It uses a
subset of tmux commands and reads `~/.pmux.conf`.

This is a development build. See the [wiki](https://github.com/oodler577/p5-App-Pmux/wiki)
for current verification and platform-specific instructions.

## Try it

Install from this source tree with the Perl that will run pmux. Use that
Perl's configured compiler and make. Unix needs IO::Pty 1.31 (the IO-Tty
distribution). Windows builds the bundled ConPTY extension. Its compiler
must be the GCC toolchain that built the target Strawberry Perl.

```sh
perl -V:version -V:archname -V:cc -V:gccversion -V:make
perl Makefile.PL
make
make test
make install
pmux new -s work
```

On Windows, open Strawberry's portable shell or make the matching
Strawberry Perl and C toolchain available from your CMD or PowerShell.
Use the tool printed by `perl -V:make` in place of `make`.

Inside pmux, `Ctrl-b |` splits right and `Ctrl-b -` splits below. Press
`Ctrl-b T` to title the current pane, `Ctrl-b ,` to name its window, and
`Ctrl-b d` to detach. From a fresh terminal run `pmux attach -t work`.

`Ctrl-b [` browses the pane's scrollback. Mouse selection begins and
ends in the originating pane. `Ctrl-b ]` pastes the copied text.
To send all retained text in pane 1 of window 0 to a file:

```sh
pmux capture-pane -p -S - -t work:0.1 > build.txt
```

For direct UTF-8 file output from Windows PowerShell as well as Unix:

```text
pmux capture-pane -S - -t work:0.1 -b export
pmux save-buffer -b export build.txt
```

Use `pmux -f ~/.tmux.conf new -s work` to explicitly share an existing
tmux configuration when starting a server. On Windows, supply a path or
use the appropriate shell's home variable. An explicit `source-file`
binding reloads the path it names. For installation, key bindings, and
scope see the [project wiki](https://github.com/oodler577/p5-App-Pmux/wiki).

## License

Same terms as Perl 5.

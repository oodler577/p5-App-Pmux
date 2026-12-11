# Platform verification

App::Pmux targets Windows with native Strawberry Perl, Linux, OpenBSD
and FreeBSD. macOS uses the Unix backend. Record the exact Perl, compiler
and terminal when confirming a platform. XS should be built with the
same GCC toolchain that built the target Perl. Strawberry includes its
matching toolchain. A BSD host whose Perl was built with Clang needs a
separate GCC-built Perl for this project build policy.

| Target | Development status |
| --- | --- |
| Linux x64 | 44 checks passed with Perl 5.38.2 and GCC 13.3.0. Includes real Pvim editing, detach and reattach, a pipeline into Pvim and Ctrl-Z followed by `fg`. The Perl 5.10.1 job also passed the command startup and core parser checks. |
| Strawberry Perl x64 | 34 checks passed on Windows Server 2022 with stock Strawberry Perl 5.42.3.1 x64 and its GCC 13.2.0. The native console test launched unmodified Pvim from a pane shell, typed into it, detached, reattached and saved the expected file. Windows 10/11 desktop mouse wheel, drag selection and system clipboard checks remain pending. |
| OpenBSD 8.0 amd64 | 44 checks passed. Perl 5.42.0 and IO::Pty were built with the same OpenBSD GCC 16.1.0 toolchain. |
| FreeBSD | Perl and IO::Pty built with GCC 14.2.0. Full interactive App::Pmux verification is outstanding. |
| macOS | Targeted by the IO::Pty backend. Native App::Pmux tests are pending. |

The [verification run](https://github.com/oodler577/p5-App-Pmux/actions/runs/48847641152) includes the compiler records, test logs, and source distribution.

For a desktop verification, start from CMD, open Pvim in the left pane,
split twice, and generate numbered lines on the right. Leave unsaved
text in Pvim. Detach, close the first terminal, and reconnect from
PowerShell. Verify the live processes and editor state. In both classic
Console Host and Windows Terminal, select history from the right pane
across a divider and paste it into another application. Try a tall
original Console Host buffer too. If the host consumes wheel events,
use **Ctrl-b [** or `capture-pane` to access retained history.

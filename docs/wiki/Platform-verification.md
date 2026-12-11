# Platform verification

App::Pmux targets Windows with native Strawberry Perl, Linux, OpenBSD
and FreeBSD. macOS uses the Unix backend. Record the exact Perl, compiler
and terminal when confirming a platform. XS should be built with the
same GCC toolchain that built the target Perl. Strawberry includes its
matching toolchain. A BSD host whose Perl was built with Clang needs a
separate GCC-built Perl for this project build policy.

| Target | Development status |
| --- | --- |
| Linux x64 | 38 checks passed on Linux x64, Perl 5.38.2 and GCC 13.3.0, including a real Pvim edit and detach/reattach. |
| Strawberry Perl x64 | Native ConPTY code and automated Windows Server checks. Windows 10/11 desktop keyboard, mouse and clipboard verification is pending. |
| OpenBSD / FreeBSD | Targeted by the IO::Pty backend. Native App::Pmux tests are pending. |
| macOS | Targeted by the IO::Pty backend. Native App::Pmux tests are pending. |

For a desktop verification, start from CMD, open Pvim in the left pane,
split twice, and generate numbered lines on the right. Leave unsaved
text in Pvim. Detach, close the first terminal, and reconnect from
PowerShell. Verify the live processes and editor state. In both classic
Console Host and Windows Terminal, select history from the right pane
across a divider and paste it into another application. Try a tall
original Console Host buffer too. If the host consumes wheel events,
use **Ctrl-b [** or `capture-pane` to access retained history.

# Scrollback and copying

Every pane has its own scrollback. With `set -g history-limit 1000`,
pmux keeps up to 1,000 scrolled-off rows per new pane plus its live screen.
The server continues collecting output during detach.

- Wheel up over a shell pane or press **Ctrl-b [**.
- Drag to select text in the pane where the selection started. Hold the
  pointer at that pane's top or bottom edge to continue scrolling. On
  release, pmux keeps the plain text in a paste buffer. Local Windows
  sessions also try to copy it to the desktop clipboard.
- In keyboard copy mode, use arrows or Page Up/Page Down. Use `g`/`G`
  to jump to the beginning/end. Space starts a selection, Enter copies,
  and `q` exits. **Ctrl-b ]** pastes the last buffer into the focused
  pane.
- Use `set -g mouse off` if the outer terminal should handle the mouse.
  In Windows Terminal, Shift-drag uses the terminal's own selection.

To get everything retained in the target pane, including visible output:

```text
pmux capture-pane -p -S - -t work:0.1
```

Omit `-S -` for the visible screen only. Add `-J` to join soft wraps.
For a direct file write:

```text
pmux capture-pane -S - -t work:0.1 -b export
pmux save-buffer -b export build.txt
```

A full-screen program such as Pvim uses an alternate screen. Use copy
mode for text currently showing in Pvim. Capture defaults to the
underlying shell screen and history.

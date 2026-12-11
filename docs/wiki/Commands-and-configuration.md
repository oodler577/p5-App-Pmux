# Commands and configuration

Press the prefix, **Ctrl-b** by default, then one of these keys.

| Key | Action |
| --- | --- |
| `\|` or `%` | Split the focused pane left/right. |
| `-` or `"` | Split the focused pane top/bottom. |
| `o` or an arrow | Change the focused pane. |
| `c`, `n`, `p`, `l`, digits | Create a window, move by index, return to the last active window or select by index. |
| `T`, `,`, `$` | Title a pane, name a window or name a session. |
| `d` | Detach. |
| `[` or Page Up | Browse scrollback. |
| `]` | Paste the latest pmux buffer. |
| `:` | Open the command prompt. |
| Ctrl-b again | Send literal Ctrl-b to the pane. Pvim uses it for page-back. |

`pmux list-panes -t work:0 -F '#{pane_id} #{pane_title}'` shows stable IDs
and pane titles. `pmux select-pane -t %2 -T "build log"` titles pane
`%2`. Use the ID emitted by your session. Use `rename-window` and
`rename-session` for their respective names.

Pmux loads `~/.pmux.conf` at server startup. `-f PATH` selects another
file at startup. A `source-file PATH` command or key binding applies
supported settings to the running server. For example:

```tmux
unbind l
set -g prefix C-b
bind-key C-r last-window
unbind %
bind | split-window -h
bind - split-window -v
bind r source-file ~/.pmux.conf
set -g default-terminal "screen-256color"
set -g history-limit 1000
```

Use `source-file ~/.tmux.conf` to share an existing file. A binding
already pointing at `.tmux.conf` continues to reload that file. Pmux
supports basic status colors, a clock, names and styles. It skips
unsupported config directives, including status command substitution.
The current layout sizes a pane when it opens, splits or closes. A
client that attaches at a smaller size clips the existing view.

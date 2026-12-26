# delctl

`delctl` queries and drives a running delta over its IPC socket. `zig build`
builds it along with delta.

```sh
delctl windows                      # also: outputs, workspaces, layers, focused, version, watch
delctl action focus_workspace 3
delctl action spawn foot -e htop
delctl notice "Build done"          # a short message on the focused window
delctl action                       # list every action and its arguments
delctl stats                        # manage/render timings and counters
```

## Commands

`outputs`
:   Outputs, their modes and VRR, and each one's workspace.

`workspaces`
:   Every workspace that exists.

`windows`
:   Every window.

`layers`
:   Inferred bar and exclusion margins per output.

`focused`
:   The focused window.

`version`
:   The running delta's version.

`stats [--reset]`
:   Manage and render timings and counters since the last reset. `--reset`
    zeroes them after printing.

`watch`
:   Follow state changes until interrupted. Prints one JSON event per line
    (`workspaces_changed`, `windows_changed`, `window_focus_changed`,
    `outputs_changed`, `show_desktop`). `show_desktop` is true while the
    scratchpad is shown or the session is locked.

`notice <text>`
:   Show a short message in a corner of the focused window. ASCII and Latin-1
    only (other characters become `?`), at most 64 characters, and cut to the
    window's width. See [Notices](config/reference.md#notices).

`action <name> [args]` {#actions}
:   Run a keybinding action. Without a name it lists every action and its
    arguments. Arguments are separate words, and everything after the name goes
    to the action, flags included. See [Actions](config/bindings.md#actions).

## Options

`--json`
:   Print delta's reply verbatim instead of a table.

## Socket

delctl finds delta through `$DELTA_SOCKET`, falling back to
`$XDG_RUNTIME_DIR/delta-$WAYLAND_DISPLAY.sock`. The protocol is
line-delimited JSON.

## Shell completions

Completions for bash, fish and zsh are in `contrib/completion/`.

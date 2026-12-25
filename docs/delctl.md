# delctl

`delctl` queries and drives a running delta over its IPC socket. Build it with
`zig build ctl`.

```sh
delctl windows                      # also: outputs, workspaces, layers, focused, version, watch
delctl action focus_workspace 3
delctl action spawn foot -e htop
delctl notice "Build done"          # a short message on the focused window
delctl action                       # list every action and its arguments
delctl stats                        # manage/render timings and counters; --reset zeroes them
```

## Commands

`outputs`
:   Outputs, their modes and VRR, and each one's workspace.

`workspaces`
:   Every workspace that exists.

`windows`
:   Every window delta knows about.

`layers`
:   Inferred bar and exclusion margins per output.

`focused`
:   The focused window, if any.

`version`
:   delta's version.

`stats [--reset]`
:   Manage and render timings and counters since the last reset. `--reset`
    zeroes them after printing.

`watch`
:   Follow state changes until interrupted. Prints one JSON event per line
    (`workspaces_changed`, `windows_changed`, `window_focus_changed`,
    `outputs_changed`).

`notice <text>`
:   Show a short message in a corner of the focused window. ASCII and Latin-1
    only (other characters become `?`), at most 64 characters, and cut to the
    window's width. See [Notices](config/reference.md#notices).

`action <name> [args]` {#actions}
:   Run a keybinding action. Without a name it lists every action and its
    arguments. Arguments are separate words; everything after a `spawn` or
    `toggle_app` belongs to the command, flags included. See
    [Actions](config/bindings.md#actions).

## Options

`--json`
:   Print delta's reply verbatim instead of a table.

## Socket

delctl finds delta through `$DELTA_SOCKET`, falling back to
`$XDG_RUNTIME_DIR/delta-$WAYLAND_DISPLAY.sock`. The protocol is
line-delimited JSON.

## Shell completions

`contrib/completion/` has completions for bash (`delctl.bash`), fish
(`delctl.fish`) and zsh (`delctl.zsh`).

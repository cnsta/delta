# Bindings and actions

## Key bindings

```zig
.modifier = .super,
.bindings = .{
    .{ .mods = .{.mod}, .keys = .{"Return"}, .action = .{ .spawn = .{"foot"} } },
    .{ .mods = .{ .mod, .shift }, .keys = .{ "h", "Left" }, .action = .{ .move_direction = .left } },
},
```

`.mods`
:   Any of `.mod`, `.shift`, `.ctrl`, `.alt`, `.super`, `.mod3`, `.mod5`.
    `.mod` stands for the top-level `.modifier`; spelling `.super` or `.alt`
    in a binding still means that exact key.

`.modifier` = `.super`
:   What `.mod` means here and in the built-in bindings: `.super`, `.alt`,
    `.ctrl`, `.mod3` or `.mod5`. Right Alt counts as `.alt` unless the layout
    makes it AltGr, which is then `.mod5`.

`.keys`
:   One or more xkb keysym names, each bound to the same action. Names are
    case-sensitive and name the unshifted symbol: `"Return"`, `"space"`,
    `"plus"`, `"F1"`. An unknown name is a config error.

`.action`
:   An action, written `.close` or with its argument, as in
    `.{ .focus_workspace = 3 }`. See [Actions](#actions).

`resize`, `focus_direction`, `focus_next` and `move_direction` repeat while
held, at `.input.repeat_delay`/`.repeat_rate`.

Omit `.bindings` to keep the built-in bindings. An empty list (`.{}`) means no
key bindings at all.

## Pointer bindings

```zig
.pointer_bindings = .{
    .{ .mods = .{.mod}, .button = .left, .action = .pointer_move },
    .{ .mods = .{.mod}, .button = .right, .action = .pointer_resize },
},
```

`.button` is `.left`, `.right`, `.middle`, `.side` or `.extra`. The example is
also the built-in default.

Dragging a tile with `pointer_move` shows where it will land on the tile under
the pointer. Near an edge it splits that tile on that side; in the middle the
two tiles swap. A drag must travel `.input.drag_threshold` pixels before it
moves anything.

## Actions

The same actions work in bindings and from
[`delctl action`](../delctl.md#actions), which takes the argument as a separate
word: `delctl action focus_workspace 3`.

### Launching

`spawn` *command, args…*
:   Run a command: `.{ .spawn = .{ "foot", "-e", "htop" } }`. The window opens
    on the workspace it was launched from (see
    [Spawn placement](rules.md#spawn-placement)).

`toggle_app` *app_id glob, command…*
:   A dropdown. The first argument is an app_id glob and the rest the command
    that starts the app. Pressing the binding slides the app in over the
    current workspace (floating, sized by its window rule), pressing it again
    hides it, and if it isn't running it is spawned.
    `.{ .toggle_app = .{ "dropdown", "foot", "--app-id", "dropdown" } }`

### Windows

`close`
:   Close the focused window.

`toggle_fullscreen`, `toggle_float`

`toggle_sticky`
:   A sticky (floating) window follows its output's workspace.

`toggle_split`
:   Flip the focused tile's split (side by side ↔ stacked) and pin it, so it
    is no longer re-derived from the tile's shape.

`resize` *`grow_width` | `shrink_width` | `grow_height` | `shrink_height`*
:   By `.layout.resize_step` pixels.

`pointer_move`, `pointer_resize`
:   Start a pointer drag; for pointer bindings.

### Focus

`focus_direction` *`left` | `right` | `up` | `down`*
:   Prefers the window you last focused in that direction, so right-then-left
    returns where you were.

`move_direction` *`left` | `right` | `up` | `down`*
:   Swap the focused tile with its neighbour in that direction (tiles only).

`focus_next`
:   Focus the workspace's least recently raised window; repeat to cycle.

`focus_last`
:   The most recently focused other window, switching workspace to reach it.

### Workspaces

`focus_workspace` *n*
:   Workspaces are numbered from 1. Picking one that is shown on another
    monitor swaps the two. With `.input.workspace_back_and_forth`, picking the
    current one goes back to the previous one.

`focus_workspace_previous`

`cycle_workspace` *`next` | `prev` | `next_occupied` | `prev_occupied`*
:   `next`/`prev` step to any workspace; the `_occupied` forms skip empty
    ones.

`send_to_workspace` *n*
:   Also switches there with `.input.follow_sent_windows`.

`scratchpad`
:   The scratchpad is one global workspace drawn over the focused output. This
    slides that output's windows away and the scratchpad's in; an empty
    scratchpad shows the desktop. `show_desktop` is a deprecated alias.

`send_to_scratchpad`
:   Send the focused window into the scratchpad, or a scratchpad window back
    to the workspace it came from.

### Session

`exit`
:   End the river session.

## Built-in bindings

Without `.bindings`, delta binds the following. The spawn bindings launch the
author's own programs (alacritty, fuzzel, zen, nautilus, byt), so you'll
want your own.

- ++"Mod"+t++ alacritty, ++"Mod"+space++ fuzzel, ++"Mod"+w++ zen
  (++"Mod"+shift+w++ private window), ++"Mod"+e++ nautilus, ++"Mod"+i++ byt
- ++"Mod"+q++ close, ++"Mod"+f++ fullscreen, ++"Mod"+shift+f++ float,
  ++"Mod"+n++ `focus_next`, ++"Mod"+v++ `toggle_split`
- ++"Mod"+h++/++"Mod"+j++/++"Mod"+k++/++"Mod"+l++ and arrows: `focus_direction`;
  with ++shift++: `move_direction`
- ++"Mod"+tab++ `scratchpad`, ++"Mod"+shift+s++ `send_to_scratchpad`
- ++"Mod"+plus++ / ++"Mod"+question++ / keypad ++plus++ grow width,
  ++"Mod"+minus++ / ++"Mod"+underscore++ / keypad ++minus++ shrink width; with
  ++shift++: height
- ++"Mod"+1++ … ++"Mod"+9++ `focus_workspace`, with ++shift++
  `send_to_workspace`
- ++"Mod"+escape++ `exit`
- ++"Mod"++ + left drag: move, ++"Mod"++ + right drag: resize

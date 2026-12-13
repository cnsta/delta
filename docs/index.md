# delta

A window manager for [river](https://codeberg.org/river/river).

River 0.5 splits the compositor from the window manager: river handles
rendering, input and output configuration, and a separate client decides where
windows go. delta is such a client, speaking `river-window-management-v1`.

Written in Zig. Two dependencies: `zig-wayland` and `zig-xkbcommon`.

!!! warning "Status"
    Usable, and I daily-drive it, but it should not be considered stable.
    Expect the config format to change and things to break; this is a spare-time
    hobby project. Contributions are appreciated, though forking the code and
    building something for yourself may suit you better.

## What works

- **Tiling:** dwindle (binary tree). A new window splits the focused or hovered
  tile on the pointer's side. Splits follow the tile's shape unless you flip one
  with `toggle_split`. Drag a tile to move it; a preview shows where it lands.
- **Windows:** floating, fullscreen, sticky floats, dropdown apps
  (`toggle_app`), keyboard and pointer resize,
  [window rules](config/rules.md).
- **Workspaces:** next/previous and back-and-forth. Picking one shown on another
  monitor swaps the two. A global scratchpad: ++super+tab++ shows it,
  ++super+shift+s++ sends a window in or back.
- **Focus:** directional focus that remembers where you came from, `focus_last`,
  pointer warping.
- **Looks:** gaps and borders that can stop at screen edges
  (`.border.style = .between`, `.gaps.bar`), server-side decorations, slide and
  fade animations paced to the monitor's refresh rate.
- **Input:** key repeat, xkb keymaps with per-device overrides, pointer
  acceleration (flat, adaptive or a maccel-style curve), touchpad settings,
  cursor theme, multi-seat.
- **Integration:** layer shell (bars, launchers, lock screens), live config
  reload, an IPC with a CLI ([`delctl`](delctl.md), which can also run any
  keybinding action).

## What's missing

One layout only, the same on every workspace. No actions to focus or send to
another output, and a workspace on an unplugged monitor stays there (super+N
still reaches it). Multi-seat is untested with more than one real seat, and
touchpad settings are untested entirely. River draws only textures and
rectangles, so there is no blur and no rounded corners.

Only tested on NixOS.

## Where to next

- [Installation](install.md): build it, run it under river.
- [NixOS module](nixos.md): the `programs.river-delta` session.
- [Configuration](config/index.md): `~/.config/delta/config.zon`.

# delta

A window manager for the [River](https://codeberg.org/river/river) compositor.
Visit the delta [documentation](https://docs.cnst.dev/delta) for further
information about features and configuration options.

River 0.5 splits the compositor from the window manager: river handles
rendering, input and output configuration, and a separate client decides where
windows go. delta is such a client, speaking `river-window-management-v1`.

Written in Zig. Two dependencies: `zig-wayland` and `zig-xkbcommon`.

## Status

Usable, I'm currently daily-driving it, however, it should not be considered
stable. Expect the config format to change, and things to break; I do this on my
spare time as a hobby.

**Works:**

- **Tiling:** dwindle (binary tree). A new window splits the focused or hovered
  tile on the pointer's side. Splits follow the tile's shape unless you flip one
  with `toggle_split`. Drag a tile to move it; a preview shows where it lands.
- **Windows:** floating, fullscreen, sticky floats, dropdown apps
  (`toggle_app`), keyboard and pointer resize, window rules.
- **Workspaces:** next/previous and back-and-forth. Picking one shown on another
  monitor swaps the two. A global scratchpad: super+Tab shows it, super+shift+s
  sends a window in or back.
- **Focus:** directional focus that remembers where you came from, `focus_last`,
  pointer warping.
- **Looks:** gaps and borders that can stop at screen edges
  (`.border.style = .between`, `.gaps.bar`), server-side decorations, slide and
  fade animations paced to the monitor's refresh rate.
- **Input:** key repeat, xkb keymaps with per-device overrides, pointer
  acceleration (flat, adaptive or a maccel-style curve), touchpad settings,
  cursor theme, multi-seat.
- **Integration:** layer shell (bars, launchers, lock screens), live config
  reload, an IPC with a CLI (`delctl`, which can also run any keybinding
  action).

**Missing:** One layout only, the same on every workspace. No actions to focus
or send to another output, and a workspace on an unplugged monitor stays there
(super+N still reaches it). Multi-seat is untested with more than one real seat,
touchpad settings are untested entirely. River draws only textures and
rectangles, so no blur or rounded corners. General hardening and time.

**Notes:** I have only tested this on NixOS and I have no immediate plans to
change this fact. The flake's `lib.withDelta` adds a delta backend to
[ashell](https://github.com/MalpenZibo/ashell), which enables its workspace
widget. The module also packages [levee](https://git.cnst.dev/cnst/levee), a
small session locker.

## Building

```text
zig build
```

Needs Zig 0.17 (the flake's River build needs 0.17.1), `wayland-client`,
`libxkbcommon`, and the Linux input headers. Run it under river:

```text
river -c /path/to/delta-wm
```

## Nix

```text
{
  inputs.delta.url = "git+https://git.cnst.dev/cnst/delta";

  # in your NixOS configuration
  imports = [ inputs.delta.nixosModules.default ];

  programs.river-delta = {
    enable = true;
    renderer = "vulkan";
  };
}
```

The module sets up a systemd user session, an XDG portal, and optionally kanshi,
levee and wl-clip-persist. See the
[NixOS module docs](https://docs.cnst.dev/delta/nixos/) for every option, and
[Installation](https://docs.cnst.dev/delta/install/#without-nixos) for the same
session without NixOS.

## Configuration

`~/.config/delta/config.zon`, reloaded when you save. Everything has a default;
`example-config.zon` is a commented starting point and the
[configuration docs](https://docs.cnst.dev/delta/config/) cover every option.

## Name

Delta, because river delta.

## License

0BSD. Derived from Isaac Freund & Vladyslav Khardel's `tinywm`.

The notice font is converted from [Iosevka](https://github.com/be5invis/Iosevka)
Term Slab. `src/util/font_data.zig` is under the SIL Open Font License 1.1
(`src/util/OFL.txt`).

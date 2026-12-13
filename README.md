# delta

A window manager for [river](https://codeberg.org/river/river).

River 0.5 splits the compositor from the window manager: river handles
rendering, input and output configuration, and a separate client decides where
windows go. delta is such a client, speaking `river-window-management-v1`.

Written in Zig. Two dependencies: `zig-wayland` and `zig-xkbcommon`.

## Status & Contribution

Usable, I'm currently daily-driving it, however, it should not be considered
stable. Expect the config format to change, and things to break; I do this on my
spare time as a hobby. Contributions are appreciated, but perhaps forking the
code and building something for yourself is more advisible.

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

**Disclaimer:** What you read below might not be completely up to date.

## Building

```
zig build
```

Needs Zig 0.17 (the flake's River build needs 0.17.1), `wayland-client`,
`libxkbcommon`, and the Linux input headers.

Run it under river:

```
river -c /path/to/delta-wm
```

## Nix

The flake exposes `packages.delta-wm`, `packages.river` (river from upstream
main with the Vulkan renderer available and two patches, see below),
`lib.withDelta` and `nixosModules.default`.

    {
      inputs.delta.url = "git+https://git.cnst.dev/cnst/delta";

      # in your NixOS configuration
      imports = [ inputs.delta.nixosModules.default ];

      programs.river-delta = {
        enable = true;
        renderer = "vulkan";
      };
    }

The module sets up a systemd user session, an XDG portal, and optionally kanshi
and `clipboard.persist` (wl-clip-persist, so a copy survives its app exiting).
Its river build carries a small wlroots patch so Wine and other X11 apps that
read the clipboard only when it changes still see Wayland copies, and a river
patch for HDR and 10-bit output (`hdr.outputs`, `renderBitDepth`; needs
`renderer = "vulkan"`).

`outputs.<connector>` describes monitors (mode, position, scale, transform, VRR,
HDR, bit depth) and generates a kanshi profile for every combination that can be
connected at once. `levee.enable` installs the locker and its PAM service,
`levee.idle.enable` locks via swayidle, and by default levee turns the outputs
off with wlopm once its fade is black. `programs.river-delta.sessionScript` is
the entry point to hand to greetd directly, rather than scraping `Exec=` out of
a desktop entry.

A system switch never restarts a running session (it would kill the terminal
running the switch). It keeps the old river and delta until you log out, and
`notifyOnUpdate` (on by default) sends a notification when an update is waiting.

### Without NixOS

`contrib/systemd/` has the same session by hand: the user unit, river's init
script, a `river-delta-session` entry point for greetd or a display manager, and
a desktop entry. Install paths are at the top of `river-delta.service`.

The config file is not generated. Write `~/.config/delta/config.zon` by hand,
delta reloads it when you save.

## Configuration

`$XDG_CONFIG_HOME/delta/config.zon`, falling back to
`~/.config/delta/config.zon`. See `example-config.zon` for the full set of
options, everything has a default and anything omitted keeps it.

```zig
.{
    .gaps = .{ .between = 8, .edge = 8, .bar = 0 }, // .bar: next to a bar, default .edge
    .accent_color = 0x4c7a5d, // focused border + drop preview; .border.focused / .drop_preview.color override
    .border = .{ .width = 2, .style = .between }, // borders only between tiles and the bar

    .input = .{
        .repeat_delay = 400, // ms
        .repeat_rate = 40,   // repeats per second
        .keyboard = .{ .layout = "se", .options = "compose:menu" },
    },

    .modifier = .super, // what .mod means in bindings: .super, .alt, .ctrl, ...
    .bindings = .{
        .{ .mods = .{.mod}, .keys = .{"Return"}, .action = .{ .spawn = .{"foot"} } },
        .{ .mods = .{.mod}, .keys = .{"q"}, .action = .close },
        .{ .mods = .{.mod}, .keys = .{ "h", "Left" }, .action = .{ .focus_direction = .left } },
    },

    .window_rules = .{
        .{ .matches = .{.{ .app_id = "vesktop" }}, .workspace = 4 },
        .{ .matches = .{.{ .app_id = "steam", .dialog = true }}, .float = false },
    },
}
```

Pointer, touchpad and cursor settings also live under `.input`; see
`example-config.zon`. Without `.keyboard`, delta leaves the keymap alone.

Without `.bindings`, delta uses built-in bindings that launch my own programs
(alacritty, fuzzel, zen, levee, ...), so you'll want your own.

Rules can also set floating `.size`/`.position` (fractions or pixels), the
`.output` to open on, `.border = false`, `.scratchpad = true` and `.sticky`; see
`example-config.zon`.

A window counts as a `.dialog` if it has a parent or a fixed size. Dialogs float
by default (a built-in rule that runs before yours, so `.float = false`
overrides it), and floating windows always stack above tiled ones.

Rules are evaluated again whenever a window changes its app_id, title or parent,
or becomes (or stops being) a dialog: GTK often sends its fixed size only after
the window has opened. A window floated by a rule after it opened is centred.
`.float`, `.fullscreen`, `.workspace`, `.output`, `.scratchpad` and `.sticky`
follow when their outcome changes, but not once you have changed that property
yourself. A rule that stops matching undoes nothing. `.focused` and `.warp`
apply only when the window maps, and a rule moving the focused window elsewhere
leaves focus where it was.

An app you launch opens on the workspace you launched it from, even if you
switched away while it was starting (`.spawn.origin_workspace`, on by default,
for `.spawn.origin_timeout_ms` = 30 s, restarted when the last window it placed
closes, so an updater can hand over to the app; an app window that appears while
the updater is still open moves over when the updater closes). This covers apps
started from bindings, `delctl action spawn` and `toggle_app`, including
whatever a launcher or wrapper script they run starts in turn. delta matches the
window through a `DELTA_SPAWN` variable in the app's environment, or failing
that its session. Rules choosing a `.workspace` or `.output` still win.

ZON rather than a bespoke format: no parser to write, no dependency to add, type
and field errors for free, and it generates cleanly from Nix.

## delctl

`delctl` queries and drives a running delta over its IPC socket:

```
delctl windows                      # also: outputs, workspaces, layers, focused, version, watch
delctl action focus_workspace 3
delctl action spawn foot -e htop
delctl action                       # list every action and its arguments
delctl stats                        # manage/render timings and counters; --reset zeroes them
```

`--json` prints delta's raw reply instead of a table. Shell completions for
bash, fish and zsh are in `contrib/completion/`.

## Design

Four rules the code follows, listed because they explain most of its shape:

**Dependencies point inward.** `main` -> `Delta` -> entities -> utilities.
Nothing imports `main`.

**Listeners record, they never act.** The protocol allows window management
state to be modified only inside a manage sequence, so events set fields and
`manage` turns them into requests.

**Compositor state is edge-triggered.** Every request is sent when its answer
changes and not otherwise, which is why `Window` carries a record of what the
compositor has already been told.

**Layouts know windows and rectangles.** A layout divides an area into boxes
that tile it exactly, `layouts/rules.zig` turns a box into a content rect. Gaps
and borders are decided in one place, so a second layout inherits them for free.

## Name

Delta, because river delta.

## License

0BSD. Derived from Isaac Freund & Vladyslav Khardel's `tinywm`.

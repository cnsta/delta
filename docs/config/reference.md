# Reference

Every option in `config.zon`, with its default. Colors are `0xRRGGBB`
integers. Lengths are logical pixels and times are milliseconds unless noted.

## Look

`.accent_color` = `0x4c7a5d`
:   The shared highlight color: focused borders and the drag-to-tile preview.
    `.border.focused` and `.drop_preview.color` override it for each.

`.secondary_color` = unset
:   Used by the scratchpad. Unset means the complement of `.border.focused`:
    the opposite hue, equally light. A gray gets a lighter or darker gray.

`.gaps.between` = `8`
:   Gap between tiles, up to `1000`. Must be even, because it is split across
    the two edges.

`.gaps.edge` = `8`
:   Gap at the output edges, up to `1000`.

`.gaps.bar` = unset
:   Gap on output edges that hold a bar (any exclusive layer-shell surface),
    up to `1000`. Unset means `.edge`. `0` suits a transparent bar.

`.border.width` = `2`
:   At most `100`.

`.border.style` = `.all`
:   `.all` borders every edge. `.between` borders only tile edges that face
    another tile or a bar, and drops the gap on the rest, so a lone tile fills
    the screen. Floats keep every edge.

`.border.focused` = `.accent_color`

`.border.inactive` = `0x504945`

`.border.scratchpad` = `.secondary_color`
:   The focused window's border in the scratchpad.

`.drop_preview.color` = `.accent_color`
:   Where a dragged tile will land. It fades in and out with `.animation`.

`.scratchpad.dim` = `0.5`
:   How strongly the wallpaper is tinted while the scratchpad is open, from `0`
    (not at all) to `1` (hidden). It fades with `.animation` and leaves out the
    area reserved by a bar.

`.scratchpad.dim_color` = unset
:   Unset means a very dark `.secondary_color`.

## Notices

A small label in a corner of a window. delta shows one on the focused window
when something was copied ("Copied text", "Copied image", "Copied files",
"Copied URL", or "Copied" for anything else), so a copy that didn't happen, such
as Ctrl+C in a terminal, shows nothing. [`delctl notice`](../delctl.md) shows
your own text.

`.notice.enabled` = `true`

`.notice.copy` = `true`
:   Confirm copies. `false` leaves only `delctl notice`.

`.notice.detect_urls` = `true`
:   Say "Copied URL" when the copied text is nothing but a web, FTP or file
    address ("Copied URLs" for several, one per line). For this, delta reads
    copied text and judges it by the first 4 KB. It is never stored, logged or
    passed on, and text marked by a password manager is not read. `false` never
    reads any of it.

`.notice.flash` = `true`
:   Briefly lighten the window's border and the label when a notice appears.
    Very light colors darken instead. Needs `.animation.enabled`.

`.notice.flash_duration` = `300`
:   From 1 to 2000.

`.notice.position` = `.bottom_right`
:   `.top_left`, `.top_right`, `.bottom_left` or `.bottom_right`.

`.notice.duration` = `1500`
:   How long it stays, from 1 to 60000. It fades in and out with `.animation`.

`.notice.scale` = `1`
:   Text size, a whole number from 1 to 4.

`.notice.color` = unset
:   Unset means the color of the window's focused border.

`.notice.text_color` = unset
:   Unset picks black or white, whichever reads better on `.notice.color`.

## Layout

`.layout.split_bias` = `1.0`
:   A tile splits side by side when its width > height × `split_bias`, and
    stacked otherwise. Splits are re-derived on every open, close and output
    change, except those set by `toggle_split` or an edge drop.

`.layout.resize_step` = `32`
:   Pixels per `resize` action, from `1` to `10000`.

## Animation

`.animation.enabled` = `true`

`.animation.duration` = `150`
:   Window movement and workspace slides. At most `60000`.

`.animation.fade_duration` = `120`
:   New windows fading in. At most `60000`.

`.animation.fade_color` = `0x282828`
:   New windows fade in from this color.

`.animation.curve` = `.ease_out`
:   `.linear`, `.ease_out`, `.ease_in_out` or `.overshoot`.

Animations are paced to each monitor's refresh rate.

## Spawning

`.spawn.origin_workspace` = `true`
:   Open an app on the workspace you launched it from. See
    [Window rules › Spawn placement](rules.md#spawn-placement).

`.spawn.origin_timeout_ms` = `30000`

`.on_error` = unset
:   A command run when a reload fails, with the diagnostic as its last
    argument. See [Reloading](index.md#reloading).

## Focus and pointer

`.input.focus_follows_pointer` = `true`

`.input.focus_new_windows` = `true`
:   A window that opens behind a fullscreen one doesn't take focus, unless it is
    a dialog of that app or a [rule](rules.md) with `.focused = true` matches.

`.input.follow_sent_windows` = `false`
:   `send_to_workspace` also switches to that workspace.

`.input.workspace_back_and_forth` = `false`
:   `focus_workspace` on the workspace you're on goes back to the previous
    one.

`.input.drag_threshold` = `10`
:   Pixels a modifier-drag must travel before it moves the window, so a plain
    modifier-click doesn't nudge it. At most `1000`.

`.input.cursor.warp` = `.focus`
:   When the pointer jumps to a window. `.none` never, `.focus` when keyboard
    focus moves, and `.spawn` also to new windows opened from the keyboard, but
    not to children or click-opened ones. Switching workspace doesn't move the
    pointer, except with `focus_last`.

`.input.cursor.theme` = unset, `.input.cursor.size` = `24`
:   The cursor river draws (over borders and the desktop), with a size from `1`
    to `512`. Also exported as `XCURSOR_THEME`/`XCURSOR_SIZE` to the programs
    delta spawns.

## Keyboard

`.input.repeat_delay` = `400`, `.input.repeat_rate` = `40`
:   Key repeat for every keyboard and for repeating bindings: delay in ms,
    rate in repeats per second (`0` = no repeat, at most `1000`).

`.input.keyboard`
:   An xkb keymap: `.rules`, `.model`, `.layout`, `.variant`, `.options`,
    applied live on reload. Leave the whole section out and delta never touches
    the keymap. Unset fields use libxkbcommon's defaults, including
    `XKB_DEFAULT_*` from river's environment. Set `.variant` along with
    `.layout`, or the default variant is dropped. xkb silently ignores unknown
    `.options`.

`.input.keyboard.devices`
:   Per-device keymaps. The first entry whose `.name` glob matches a
    keyboard's name replaces the top-level names for that keyboard. delta logs
    `keyboard <name>` at startup.

```zig
.keyboard = .{
    .layout = "se",
    .variant = "nodeadkeys",
    .options = "ctrl:swapcaps",
    .devices = .{
        .{ .name = "*Ducky*", .layout = "us", .options = "ctrl:swapcaps" },
    },
},
```

## Touchpad

`.input.touchpad` applies to devices that can tap. Every field is unset by
default, which keeps libinput's default:

- `.tap`, `.drag`, `.natural_scroll`, `.dwt`, `.dwtp`, `.middle_emulation`,
  `.left_handed`: booleans.
- `.tap_button_map`, `.clickfinger_button_map`: `.lrm` or `.lmr`.
- `.drag_lock`: `.disabled`, `.timeout` or `.sticky`.
- `.three_finger_drag`: `.disabled`, `.three_fingers` or `.four_fingers`.
- `.scroll_method`: `.none`, `.two_finger` or `.edge`.
- `.click_method`: `.none`, `.button_areas` or `.clickfinger`.
- `.send_events`: `.enabled`, `.disabled` or `.disabled_on_external_mouse`.
- `.accel_profile`: `.flat` or `.adaptive`.
- `.accel_speed`: −1 to 1.

```zig
.touchpad = .{ .tap = true, .natural_scroll = true, .dwt = true, .click_method = .clickfinger, .accel_speed = 0.2 },
```

!!! note
    Touchpad settings are untested on real hardware.

## Pointer

`.input.pointer` applies to every other pointer.

`.accel_profile` = unset
:   `.flat`, `.adaptive` or `.custom`. `.custom` requires `.accel_curve`, and
    `.accel_curve` requires `.custom`.

`.accel_speed` = unset
:   −1 to 1.

`.accel_curve`
:   A [maccel](https://github.com/Gnarus-G/maccel) curve, with the same
    parameter names and defaults:

    - `.mode` = `.linear`: uses `.accel` (`0`), `.offset` (`0`),
      `.output_cap` (`0`).
    - `.mode = .natural`: uses `.decay_rate` (`0.1`), `.offset`, `.limit`
      (`1.5`).
    - `.mode = .synchronous`: uses `.gamma` (`1`), `.smooth` (`0.5`),
      `.motivity` (`1.5`), `.sync_speed` (`5`).
    - Any mode: `.sens_mult` (`1`), `.input_dpi` (`1000`) and `.max_speed`
      (`64`).

    Leave `.input_dpi` at 1000 if udev's hwdb already sets `MOUSE_DPI`.
    `.max_speed` is the fastest input speed in counts/ms the curve covers.
    Beyond it libinput extrapolates linearly.

    maccel's `yx_ratio` and `angle_rotation` aren't supported.

```zig
.pointer = .{
    .accel_profile = .custom,
    .accel_curve = .{ .mode = .linear, .accel = 0.3, .offset = 2, .output_cap = 2 },
},
```

## Bindings and rules

`.modifier`, `.bindings` and `.pointer_bindings` are covered in
[Bindings and actions](bindings.md), and `.window_rules` in
[Window rules](rules.md).

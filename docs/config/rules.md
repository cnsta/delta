# Window rules

```zig
.window_rules = .{
    .{ .matches = .{.{ .app_id = "vesktop" }}, .workspace = 4 },
    .{ .matches = .{.{ .app_id = "obs" }}, .output = "HDMI-*" },
    .{
        .matches = .{.{ .app_id = "dropdown" }},
        .float = true,
        .size = .{ .width = 0.6, .height = 0.5 },
        .position = .{ .x = 0.5, .y = 0 },
    },
    .{
        .matches = .{.{ .title = "Picture-in-Picture" }},
        .float = true,
        .sticky = true,
        .size = .{ .width = 480, .height = 270 },
        .position = .{ .x = 1, .y = 1 },
    },
    .{ .matches = .{.{ .app_id = "steam", .dialog = true }}, .float = false },
},
```

Every matching rule applies, with later rules winning per field.

## Matching

`.matches`
:   A list of matchers. Any one matching is enough. An empty list matches
    every window.

`.excludes`
:   A list of matchers. None may match.

A matcher takes `.app_id` and `.title` (globs) and `.dialog` (a boolean). All
the fields given must match.

A window counts as a **dialog** if it has a parent or a fixed size. Dialogs
float by default. This is a built-in rule that runs before yours, so
`.float = false` overrides it. Floating windows always stack above tiled ones.

## Effects

`.float`, `.fullscreen`, `.scratchpad`

`.workspace`
:   1 to 9.

`.output`
:   An output name glob. The window opens on that output's current workspace.

`.size = .{ .width, .height }`
:   Floating size, used when the window first floats. Values ≤ 1 are fractions
    of the work area, larger values are pixels.

`.position = .{ .x, .y }`
:   Floating position. Values ≤ 1 are fractions of the free space (0 =
    left/top, 0.5 = centered, 1 = right/bottom), larger values are pixels. With
    no `.position` the window is centered on its parent, or on the work area if
    it has none.

`.border = false`
:   No border and no inset.

`.sticky`
:   The window floats and follows its output's workspace.

`.focused`, `.warp`
:   Whether the window takes focus, and whether the pointer warps to it, when
    it opens. `.warp` only matters with `.input.cursor.warp = .spawn`, where it
    overrides [which new windows](reference.md#focus-and-pointer) the pointer
    warps to.

Without a `.workspace`, `.output` or `.scratchpad` rule, a window with a parent
opens on its parent's workspace.

## When rules apply

Rules are evaluated again whenever a window changes its app_id, title or
parent, or becomes (or stops being) a dialog. GTK often sends its fixed size
only after the window has opened. A window that a rule floats after it opened
is placed as if it had opened floating.

`.float`, `.fullscreen`, `.workspace`, `.output`, `.scratchpad` and `.sticky`
follow when their outcome changes. Except for `.sticky`, they no longer do once
you have changed that property yourself. A rule that stops matching undoes
nothing. `.focused` and `.warp` apply only when the window opens, and a rule
that moves the focused window elsewhere leaves focus where it was.

## Spawn placement

An app you launch opens on the workspace you launched it from, even if you
switched away while it was starting. This covers apps started from bindings,
`delctl action spawn` and `toggle_app`, including whatever a launcher or
wrapper script they run starts in turn. Rules choosing a `.workspace` or
`.output` still win. A window opening on a hidden workspace doesn't take focus.

The origin holds for `.spawn.origin_timeout_ms` (default 30 s) after the
launch. The timer restarts when the last window it placed closes and its
process has no other window left, so an updater can hand over to the app. An
app window that appears while the updater is still open moves over when the
updater closes, unless you clicked it or typed in it. An app that had windows
open before that (one you started from a terminal you then closed, say) isn't
pulled back.

delta matches a window to its launch through a `DELTA_SPAWN` variable in the
app's environment, or failing that its session. X11 apps match too.

A single-instance app (a browser, say) launched again from another workspace
hands the request to its running process, so the new window can't be told
apart by its environment. When an app that already has a window open shows
another while a newer launch of the same app hasn't shown anything yet, delta
doesn't guess: the window opens where you are. delta compares the launched
program's name with the window's app_id and process name. A launch through a
wrapper (`sh -c`, `uwsm app`, `flatpak run`) could be any app, so it counts
for all of them.

Turn it off with `.spawn = .{ .origin_workspace = false }`.

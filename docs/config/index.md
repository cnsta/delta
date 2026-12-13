# Configuration

delta reads `$XDG_CONFIG_HOME/delta/config.zon`, falling back to
`~/.config/delta/config.zon`. The file is optional: every field has a default,
and anything you omit keeps it. `example-config.zon` in the repository is a
commented starting point.

```zig
.{
    .gaps = .{ .between = 8, .edge = 8, .bar = 0 }, // .bar: next to a bar, default .edge
    .accent_color = 0x4c7a5d, // focused border + drop preview
    .border = .{ .width = 2, .style = .between }, // borders only between tiles and the bar

    .input = .{
        .repeat_delay = 400, // ms
        .repeat_rate = 40,   // repeats per second
        .keyboard = .{ .layout = "se", .options = "compose:menu" },
    },

    .modifier = .super, // what .mod means in bindings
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

- [Reference](reference.md): every option and its default.
- [Bindings and actions](bindings.md): keys, buttons and what they can do.
- [Window rules](rules.md): per-app placement, floating and sizing.

## Reloading

delta watches the file and reloads it when you save. Bindings, the keymap, input
devices and the cursor theme are applied live.

If the new file has an error, delta logs it, **keeps the running
configuration**, and runs `.on_error` with the message as its last argument:

```zig
.on_error = .{ "notify-send", "delta: config error" },
```

Errors carry a position, such as `config:12:5: error: ...`. Unknown fields are
errors too, so a typo reports itself instead of being silently ignored.

## Why ZON

ZON is Zig's own data format. Using it means delta needs no parser of its own
and no extra dependency, type and field errors come for free, and it generates
cleanly from Nix.

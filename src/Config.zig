const std = @import("std");

const Allocator = std.mem.Allocator;
const zon = std.zon;
const xkb = @import("xkbcommon");
const glob = @import("util/glob.zig");
const anim = @import("util/animation.zig");
const accel_curve = @import("util/accel_curve.zig");
const color = @import("util/color.zig");
const Io = std.Io;
const Action = @import("input/action.zig").Action;

const Config = @This();

const log = std.log.scoped(.default);

accent_color: u24 = 0x4c7a5d,
secondary_color: ?u24 = null,
gaps: Gaps = .{},
border: Border = .{},
drop_preview: DropPreview = .{},
notice: Notice = .{},
input: Input = .{},
layout: Layout = .{},
animation: Animation = .{},
scratchpad: Scratchpad = .{},
spawn: Spawn = .{},

modifier: Modifier = .super,
bindings: ?[]const Binding = null,
on_error: ?[]const []const u8 = null,
pointer_bindings: ?[]const PointerBinding = null,
window_rules: []const WindowRule = &.{},

pub const Gaps = struct {
    between: i32 = 8,
    edge: i32 = 8,
    bar: ?i32 = null,
};

pub const Border = struct {
    width: i32 = 2,
    style: Style = .all,
    /// null = `accent_color`.
    focused: ?u24 = null,
    inactive: u24 = 0x504945,
    /// The focused window's in the scratchpad. null = `secondary_color`.
    scratchpad: ?u24 = null,

    pub const Style = enum { all, between };
};

pub const DropPreview = struct {
    color: ?u24 = null,
};

pub const Notice = struct {
    enabled: bool = true,
    copy: bool = true,
    /// Reads the start of copied text to say "Copied URL".
    detect_urls: bool = true,
    flash: bool = true,
    flash_duration: i64 = 300,
    position: Position = .bottom_right,
    duration: i64 = 1500,
    scale: i32 = 1,
    /// null = the window's border color.
    color: ?u24 = null,
    /// null = black or white, whichever contrasts more.
    text_color: ?u24 = null,

    pub const Position = enum { top_left, top_right, bottom_left, bottom_right };
};

pub const Scratchpad = struct {
    /// Opacity of the color over the wallpaper while it is open.
    dim: f32 = 0.5,
    /// null = a very dark `secondary_color`.
    dim_color: ?u24 = null,
};

pub const Spawn = struct {
    origin_workspace: bool = true,
    origin_timeout_ms: u32 = 30_000,
};

pub fn focusedBorder(config: *const Config) u24 {
    return config.border.focused orelse config.accent_color;
}

pub fn dropPreviewColor(config: *const Config) u24 {
    return config.drop_preview.color orelse config.accent_color;
}

pub fn secondaryColor(config: *const Config) u24 {
    return config.secondary_color orelse color.complement(config.focusedBorder());
}

pub fn scratchpadBorder(config: *const Config) u24 {
    return config.border.scratchpad orelse config.secondaryColor();
}

pub fn scratchpadDimColor(config: *const Config) u24 {
    return config.scratchpad.dim_color orelse color.shade(config.secondaryColor());
}

/// Computes the unset ones once, not for every window and frame.
fn deriveColors(config: *Config) void {
    config.secondary_color = config.secondaryColor();
    config.scratchpad.dim_color = config.scratchpadDimColor();
}

pub fn noticeColor(config: *const Config, border: u24) u24 {
    return config.notice.color orelse border;
}

pub fn noticeTextColor(config: *const Config, border: u24) u24 {
    return config.notice.text_color orelse color.contrasting(config.noticeColor(border));
}

pub const Input = struct {
    repeat_delay: u32 = 400,
    repeat_rate: u32 = 40,

    keyboard: Keyboard = .{},

    focus_follows_pointer: bool = true,
    focus_new_windows: bool = true,
    follow_sent_windows: bool = false,
    workspace_back_and_forth: bool = false,

    cursor: Cursor = .{},
    drag_threshold: i32 = 10,

    touchpad: Touchpad = .{},
    pointer: Pointer = .{},
};

pub const Touchpad = struct {
    tap: ?bool = null,
    tap_button_map: ?ButtonMap = null,
    drag: ?bool = null,
    drag_lock: ?DragLock = null,
    three_finger_drag: ?ThreeFingerDrag = null,

    natural_scroll: ?bool = null,
    scroll_method: ?ScrollMethod = null,
    click_method: ?ClickMethod = null,
    clickfinger_button_map: ?ButtonMap = null,

    dwt: ?bool = null,
    dwtp: ?bool = null,
    middle_emulation: ?bool = null,
    left_handed: ?bool = null,
    send_events: ?SendEvents = null,

    accel_profile: ?AccelProfile = null,
    accel_speed: ?f64 = null,

    pub const ButtonMap = enum { lrm, lmr };
    pub const DragLock = enum { disabled, timeout, sticky };
    pub const ThreeFingerDrag = enum { disabled, three_fingers, four_fingers };
    pub const ScrollMethod = enum { none, two_finger, edge };
    pub const ClickMethod = enum { none, button_areas, clickfinger };
    pub const SendEvents = enum { enabled, disabled, disabled_on_external_mouse };
    pub const AccelProfile = enum { flat, adaptive };
};

pub const Keyboard = struct {
    rules: ?[:0]const u8 = null,
    model: ?[:0]const u8 = null,
    layout: ?[:0]const u8 = null,
    variant: ?[:0]const u8 = null,
    options: ?[:0]const u8 = null,

    devices: []const Device = &.{},

    pub const Device = struct {
        name: []const u8,

        rules: ?[:0]const u8 = null,
        model: ?[:0]const u8 = null,
        layout: ?[:0]const u8 = null,
        variant: ?[:0]const u8 = null,
        options: ?[:0]const u8 = null,
    };

    pub const Names = struct {
        rules: ?[:0]const u8 = null,
        model: ?[:0]const u8 = null,
        layout: ?[:0]const u8 = null,
        variant: ?[:0]const u8 = null,
        options: ?[:0]const u8 = null,

        fn of(x: anytype) Names {
            return .{
                .rules = x.rules,
                .model = x.model,
                .layout = x.layout,
                .variant = x.variant,
                .options = x.options,
            };
        }

        pub fn compile(names: Names, context: *xkb.Context) ?*xkb.Keymap {
            const rmlvo: xkb.RuleNames = .{
                .rules = if (names.rules) |s| s.ptr else null,
                .model = if (names.model) |s| s.ptr else null,
                .layout = if (names.layout) |s| s.ptr else null,
                .variant = if (names.variant) |s| s.ptr else null,
                .options = if (names.options) |s| s.ptr else null,
            };
            return xkb.Keymap.newFromNames(context, &rmlvo, .no_flags);
        }

        pub fn format(names: Names, w: *Io.Writer) Io.Writer.Error!void {
            var any = false;
            inline for (.{ "rules", "model", "layout", "variant", "options" }) |field| {
                if (@field(names, field)) |value| {
                    try w.print("{s}{s} \"{s}\"", .{ if (any) ", " else "", field, value });
                    any = true;
                }
            }
            if (!any) try w.writeAll("defaults");
        }
    };

    pub const Source = ?usize;

    pub fn configured(kb: Keyboard) bool {
        const top = Names.of(kb);
        return kb.devices.len > 0 or top.rules != null or top.model != null or
            top.layout != null or top.variant != null or top.options != null;
    }

    pub fn pick(kb: Keyboard, device_name: ?[]const u8) Source {
        const name = device_name orelse return null;
        for (kb.devices, 0..) |device, i| {
            if (glob.match(device.name, name)) return i;
        }
        return null;
    }

    pub fn namesFor(kb: Keyboard, source: Source) Names {
        return if (source) |i| .of(kb.devices[i]) else .of(kb);
    }
};

pub const Pointer = struct {
    accel_profile: ?AccelProfile = null,
    accel_speed: ?f64 = null,
    accel_curve: ?accel_curve.Curve = null,

    pub const AccelProfile = enum { flat, adaptive, custom };
};

pub const Cursor = struct {
    warp: Warp = .focus,

    theme: ?[:0]const u8 = null,
    size: u32 = 24,

    pub fn sameTheme(a: Cursor, b: Cursor) bool {
        if (a.size != b.size) return false;
        const x = a.theme orelse return b.theme == null;
        return std.mem.eql(u8, x, b.theme orelse return false);
    }

    pub const Warp = enum {
        none,
        focus,
        spawn,
    };
};

pub const Layout = struct {
    split_bias: f32 = 1.0,

    resize_step: i32 = 32,
};

pub const Modifier = enum {
    /// Placeholder for the top-level `.modifier`.
    mod,
    shift,
    ctrl,
    alt,
    super,
    mod3,
    mod5,

    pub fn resolve(m: Modifier, main: Modifier) Modifier {
        return if (m == .mod) main else m;
    }
};

pub const Binding = struct {
    mods: []const Modifier = &.{},
    keys: []const [:0]const u8,

    action: Action,
};

pub fn keysym(name: [:0]const u8) ?xkb.Keysym {
    const sym = xkb.Keysym.fromName(name, .no_flags);
    return if (sym == .NoSymbol) null else sym;
}

pub const PointerBinding = struct {
    mods: []const Modifier = &.{},

    button: Button,

    action: Action,

    pub const Button = enum { left, right, middle, side, extra };
};

pub const Animation = struct {
    enabled: bool = true,
    duration: i64 = 150,
    fade_duration: i64 = 120,
    fade_color: u24 = 0x282828,
    curve: anim.Curve = .ease_out,
};

pub const WindowRule = struct {
    matches: []const Match = &.{},

    excludes: []const Match = &.{},
    float: ?bool = null,
    fullscreen: ?bool = null,
    workspace: ?u32 = null,
    focused: ?bool = null,
    warp: ?bool = null,
    size: ?RuleSize = null,
    position: ?RulePosition = null,
    output: ?[]const u8 = null,
    border: ?bool = null,
    scratchpad: ?bool = null,
    sticky: ?bool = null,
};

pub const RuleSize = struct { width: f32, height: f32 };
pub const RulePosition = struct { x: f32, y: f32 };

pub const Match = struct {
    app_id: ?[]const u8 = null,
    title: ?[]const u8 = null,

    dialog: ?bool = null,
};

pub const Candidate = struct {
    app_id: ?[]const u8,
    title: ?[]const u8,
    dialog: bool,
};

pub const Resolved = struct {
    float: ?bool = null,
    fullscreen: ?bool = null,
    workspace: ?u32 = null,
    focused: ?bool = null,
    warp: ?bool = null,
    size: ?RuleSize = null,
    position: ?RulePosition = null,
    output: ?OutputPattern = null,
    border: ?bool = null,
    scratchpad: ?bool = null,
    sticky: ?bool = null,

    pub const OutputPattern = struct {
        text: []const u8,
        hash: u64,

        fn of(text: []const u8) OutputPattern {
            return .{ .text = text, .hash = std.hash.Wyhash.hash(0, text) };
        }
    };

    pub fn changed(prev: Resolved, next: Resolved) Resolved {
        return .{
            .float = newOpinion(bool, prev.float, next.float),
            .fullscreen = newOpinion(bool, prev.fullscreen, next.fullscreen),
            .workspace = newOpinion(u32, prev.workspace, next.workspace),
            .output = if (next.output) |o|
                (if (prev.output != null and prev.output.?.hash == o.hash) null else o)
            else
                null,
            .scratchpad = newOpinion(bool, prev.scratchpad, next.scratchpad),
            .sticky = newOpinion(bool, prev.sticky, next.sticky),
        };
    }

    fn newOpinion(comptime T: type, prev: ?T, next: ?T) ?T {
        const value = next orelse return null;
        if (prev) |p| {
            if (p == value) return null;
        }
        return value;
    }
};

pub fn resolve(config: *const Config, candidate: Candidate) Resolved {
    // Built-in lowest-priority rule: dialogs float.
    var result: Resolved = .{ .float = if (candidate.dialog) true else null };

    for (config.window_rules) |rule| {
        if (!applies(rule, candidate)) continue;

        if (rule.float) |v| result.float = v;
        if (rule.fullscreen) |v| result.fullscreen = v;
        if (rule.workspace) |v| result.workspace = v;
        if (rule.focused) |v| result.focused = v;
        if (rule.warp) |v| result.warp = v;
        if (rule.size) |v| result.size = v;
        if (rule.position) |v| result.position = v;
        if (rule.output) |v| result.output = .of(v);
        if (rule.border) |v| result.border = v;
        if (rule.scratchpad) |v| result.scratchpad = v;
        if (rule.sticky) |v| result.sticky = v;
    }

    return result;
}

fn applies(rule: WindowRule, candidate: Candidate) bool {
    if (rule.matches.len > 0) {
        var any = false;
        for (rule.matches) |m| {
            if (test_(m, candidate)) {
                any = true;
                break;
            }
        }
        if (!any) return false;
    }

    for (rule.excludes) |m| {
        if (test_(m, candidate)) return false;
    }

    return true;
}

fn test_(m: Match, candidate: Candidate) bool {
    if (m.app_id) |pattern| {
        const value = candidate.app_id orelse return false;
        if (!glob.match(pattern, value)) return false;
    }

    if (m.title) |pattern| {
        const value = candidate.title orelse return false;
        if (!glob.match(pattern, value)) return false;
    }

    if (m.dialog) |want| {
        if (candidate.dialog != want) return false;
    }

    return true;
}

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    config: Config,

    pub fn deinit(loaded: *Loaded) void {
        loaded.arena.deinit();
        loaded.* = undefined;
    }
};

pub fn parse(gpa: Allocator, source: [:0]const u8, report: *?[]const u8) error{OutOfMemory}!?Loaded {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    var diag: zon.parse.Diagnostics = undefined;

    var config = zon.parse.fromSlice(Config, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diag,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            report.* = try std.fmt.allocPrint(gpa, "{f}", .{diag.fmt("config")});
            arena.deinit();
            return null;
        },
    };

    if (try validate(gpa, config, report)) {
        arena.deinit();
        return null;
    }
    config.deriveColors();

    return .{ .arena = arena, .config = config };
}

fn validate(gpa: Allocator, config: Config, report: *?[]const u8) error{OutOfMemory}!bool {
    if (config.modifier == .mod) {
        report.* = try gpa.dupe(u8, "modifier must be a real key (.super, .alt, .ctrl, ...), not .mod");
        return true;
    }

    if (@rem(config.gaps.between, 2) != 0) {
        report.* = try std.fmt.allocPrint(
            gpa,
            "gaps.between must be even so it can be split across two edges, found {d}",
            .{config.gaps.between},
        );
        return true;
    }

    if (try validateRanges(gpa, config, report)) return true;

    if (config.input.touchpad.accel_speed) |speed| {
        if (!(speed >= -1 and speed <= 1)) {
            report.* = try std.fmt.allocPrint(
                gpa,
                "input.touchpad.accel_speed must be between -1 and 1, found {d}",
                .{speed},
            );
            return true;
        }
    }

    const pointer = config.input.pointer;
    if (pointer.accel_speed) |speed| {
        if (!(speed >= -1 and speed <= 1)) {
            report.* = try std.fmt.allocPrint(
                gpa,
                "input.pointer.accel_speed must be between -1 and 1, found {d}",
                .{speed},
            );
            return true;
        }
    }
    if ((pointer.accel_profile == .custom) != (pointer.accel_curve != null)) {
        report.* = try gpa.dupe(u8, "input.pointer.accel_curve needs .accel_profile = .custom, and vice versa");
        return true;
    }
    if (pointer.accel_curve) |curve| {
        if (accel_curve.check(curve)) |reason| {
            report.* = try std.fmt.allocPrint(gpa, "input.pointer.accel_curve: {s}", .{reason});
            return true;
        }
    }

    if (config.input.repeat_rate > 1000) {
        report.* = try std.fmt.allocPrint(
            gpa,
            "input.repeat_rate is repeats per second and must be at most 1000, found {d}",
            .{config.input.repeat_rate},
        );
        return true;
    }
    if (config.input.repeat_delay > std.math.maxInt(i32)) {
        report.* = try std.fmt.allocPrint(gpa, "input.repeat_delay is too large: {d}", .{config.input.repeat_delay});
        return true;
    }

    if (try validateKeyboard(gpa, config.input.keyboard, report)) return true;

    if (config.layout.split_bias <= 0 or !std.math.isFinite(config.layout.split_bias)) {
        report.* = try std.fmt.allocPrint(
            gpa,
            "layout.split_bias must be a positive, finite number, found {d}",
            .{config.layout.split_bias},
        );
        return true;
    }

    if (!(config.scratchpad.dim >= 0 and config.scratchpad.dim <= 1)) {
        report.* = try std.fmt.allocPrint(
            gpa,
            "scratchpad.dim must be between 0 and 1, found {d}",
            .{config.scratchpad.dim},
        );
        return true;
    }

    if (config.bindings) |bindings| {
        for (bindings) |binding| {
            if (binding.action.invalid()) |reason| {
                report.* = try std.fmt.allocPrint(gpa, "binding .{s}: {s}", .{ @tagName(binding.action), reason });
                return true;
            }
            if (binding.keys.len == 0) {
                report.* = try std.fmt.allocPrint(gpa, "a binding needs at least one key", .{});
                return true;
            }

            for (binding.keys) |name| {
                if (keysym(name) != null) continue;

                report.* = try std.fmt.allocPrint(
                    gpa,
                    "unknown key name '{s}' -- these are xkb keysym names, case " ++
                        "sensitive, and name the unshifted symbol: \"Return\", " ++
                        "\"space\", \"plus\", \"F1\"",
                    .{name},
                );
                return true;
            }
        }
    }
    if (config.pointer_bindings) |bindings| {
        for (bindings) |binding| {
            if (binding.action.invalid()) |reason| {
                report.* = try std.fmt.allocPrint(gpa, "pointer binding .{s}: {s}", .{ @tagName(binding.action), reason });
                return true;
            }
        }
    }
    for (config.window_rules) |rule| {
        if (rule.size) |size| {
            if (!(size.width > 0 and size.height > 0) or !std.math.isFinite(size.width) or !std.math.isFinite(size.height)) {
                report.* = try std.fmt.allocPrint(gpa, "window rule .size must be positive, found {d}x{d}", .{ size.width, size.height });
                return true;
            }
        }
        if (rule.position) |pos| {
            if (!(pos.x >= 0 and pos.y >= 0) or !std.math.isFinite(pos.x) or !std.math.isFinite(pos.y)) {
                report.* = try std.fmt.allocPrint(gpa, "window rule .position must not be negative, found {d},{d}", .{ pos.x, pos.y });
                return true;
            }
        }
        if (rule.workspace) |id| {
            if (id < 1 or id > 9) {
                report.* = try std.fmt.allocPrint(
                    gpa,
                    "workspace must be between 1 and 9, found {d}",
                    .{id},
                );
                return true;
            }
        }
    }
    return false;
}

/// Everything beyond these is a typo, and large enough ones overflow the layout.
fn validateRanges(gpa: Allocator, config: Config, report: *?[]const u8) error{OutOfMemory}!bool {
    const Range = struct { []const u8, i64, i64, i64 };
    for ([_]Range{
        .{ "gaps.between", config.gaps.between, 0, 1000 },
        .{ "gaps.edge", config.gaps.edge, 0, 1000 },
        .{ "gaps.bar", config.gaps.bar orelse 0, 0, 1000 },
        .{ "border.width", config.border.width, 0, 100 },
        .{ "layout.resize_step", config.layout.resize_step, 1, 10_000 },
        .{ "animation.duration", config.animation.duration, 0, 60_000 },
        .{ "animation.fade_duration", config.animation.fade_duration, 0, 60_000 },
        .{ "notice.duration", config.notice.duration, 1, 60_000 },
        .{ "notice.flash_duration", config.notice.flash_duration, 1, 2000 },
        .{ "notice.scale", config.notice.scale, 1, 4 },
        .{ "input.drag_threshold", config.input.drag_threshold, 0, 1000 },
        .{ "input.cursor.size", config.input.cursor.size, 1, 512 },
    }) |range| {
        const name, const value, const low, const high = range;
        if (value >= low and value <= high) continue;
        report.* = try std.fmt.allocPrint(gpa, "{s} must be between {d} and {d}, found {d}", .{ name, low, high, value });
        return true;
    }
    return false;
}

fn validateKeyboard(gpa: Allocator, kb: Keyboard, report: *?[]const u8) error{OutOfMemory}!bool {
    if (!kb.configured()) return false;

    const context = xkb.Context.new(.no_flags) orelse {
        report.* = try gpa.dupe(u8, "input.keyboard: cannot create an xkb context");
        return true;
    };
    defer context.unref();

    var source: Keyboard.Source = null;
    while (true) {
        const names = kb.namesFor(source);
        if (names.compile(context)) |keymap| {
            keymap.unref();
        } else {
            report.* = if (source) |i|
                try std.fmt.allocPrint(gpa, "input.keyboard.devices[{d}]: cannot compile an xkb keymap from {f}", .{ i, names })
            else
                try std.fmt.allocPrint(gpa, "input.keyboard: cannot compile an xkb keymap from {f}", .{names});
            return true;
        }

        const next = if (source) |i| i + 1 else 0;
        if (next >= kb.devices.len) break;
        source = next;
    }
    return false;
}

const max_bytes = 1 << 20;

pub fn load(
    gpa: Allocator,
    io: Io,
    path: []const u8,
    report: *?[]const u8,
) error{OutOfMemory}!?Loaded {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            report.* = try std.fmt.allocPrint(gpa, "cannot open {s}: {t}", .{ path, err });
            return null;
        },
    };
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buffer);

    const source = file_reader.interface.allocRemainingAlignedSentinel(
        gpa,
        .limited(max_bytes),
        .of(u8),
        0,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.* = try std.fmt.allocPrint(gpa, "cannot read {s}: {t}", .{ path, err });
            return null;
        },
    };
    defer gpa.free(source);

    return parse(gpa, source, report);
}

pub fn defaultPath(gpa: Allocator, environ: *const std.process.Environ.Map) !?[]const u8 {
    if (environ.get("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) {
            const path = try std.fmt.allocPrint(gpa, "{s}/delta/config.zon", .{xdg});
            return path;
        }
    }

    if (environ.get("HOME")) |home| {
        if (home.len > 0) {
            const path = try std.fmt.allocPrint(gpa, "{s}/.config/delta/config.zon", .{home});
            return path;
        }
    }

    return null;
}

test "an empty config is all defaults" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa, ".{}", &report)).?;
    defer loaded.deinit();

    try std.testing.expectEqual(@as(i32, 8), loaded.config.gaps.between);
    try std.testing.expectEqual(Cursor.Warp.focus, loaded.config.input.cursor.warp);
    try std.testing.expect(loaded.config.spawn.origin_workspace);
    try std.testing.expectEqual(@as(u32, 30_000), loaded.config.spawn.origin_timeout_ms);
    try std.testing.expect(report == null);
}

test "spawn origin can be turned off or shortened" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa, ".{ .spawn = .{ .origin_workspace = false, .origin_timeout_ms = 5000 } }", &report)).?;
    defer loaded.deinit();

    try std.testing.expect(!loaded.config.spawn.origin_workspace);
    try std.testing.expectEqual(@as(u32, 5000), loaded.config.spawn.origin_timeout_ms);
}

test "a partial config leaves the rest at defaults" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{
        \\    .gaps = .{ .between = 4 },
        \\    .input = .{ .cursor = .{ .warp = .none } },
        \\    .animation = .{ .enabled = false },
        \\}
    , &report)).?;
    defer loaded.deinit();

    try std.testing.expectEqual(@as(i32, 4), loaded.config.gaps.between);
    try std.testing.expectEqual(@as(i32, 8), loaded.config.gaps.edge);
    try std.testing.expectEqual(Cursor.Warp.none, loaded.config.input.cursor.warp);
    try std.testing.expectEqual(@as(i32, 2), loaded.config.border.width);
    try std.testing.expectEqual(false, loaded.config.animation.enabled);
    try std.testing.expectEqual(null, loaded.config.input.cursor.theme);
}

test "a cursor theme parses as a sentinel string" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .input = .{ .cursor = .{ .theme = "Bibata-Modern-Ice", .size = 32 } } }
    , &report)).?;
    defer loaded.deinit();

    const theme = loaded.config.input.cursor.theme.?;
    try std.testing.expectEqualStrings("Bibata-Modern-Ice", theme);
    try std.testing.expectEqual(@as(u8, 0), theme.ptr[theme.len]);
    try std.testing.expectEqual(@as(u32, 32), loaded.config.input.cursor.size);
}

test "touchpad settings parse, and unset ones stay null" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .input = .{ .touchpad = .{
        \\    .tap = true,
        \\    .natural_scroll = true,
        \\    .click_method = .clickfinger,
        \\    .drag_lock = .sticky,
        \\    .accel_speed = 0.25,
        \\} } }
    , &report)).?;
    defer loaded.deinit();

    const touchpad = loaded.config.input.touchpad;
    try std.testing.expectEqual(true, touchpad.tap.?);
    try std.testing.expectEqual(true, touchpad.natural_scroll.?);
    try std.testing.expectEqual(Touchpad.ClickMethod.clickfinger, touchpad.click_method.?);
    try std.testing.expectEqual(Touchpad.DragLock.sticky, touchpad.drag_lock.?);
    try std.testing.expectEqual(@as(f64, 0.25), touchpad.accel_speed.?);
    try std.testing.expect(touchpad.dwt == null);
    try std.testing.expect(touchpad.scroll_method == null);
}

test "touchpad accel_speed is range checked" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa, ".{ .input = .{ .touchpad = .{ .accel_speed = 1.5 } } }", &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "accel_speed") != null);
}

test "pointer accel_curve parses and pairs with the custom profile" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .input = .{ .pointer = .{
        \\    .accel_profile = .custom,
        \\    .accel_curve = .{ .mode = .natural, .decay_rate = 0.2, .limit = 2 },
        \\} } }
    , &report)).?;
    defer loaded.deinit();
    const curve = loaded.config.input.pointer.accel_curve.?;
    try std.testing.expectEqual(accel_curve.Mode.natural, curve.mode);
    try std.testing.expectEqual(@as(f64, 2), curve.limit);
    try std.testing.expectEqual(@as(f64, 5), curve.sync_speed);

    try std.testing.expect(try parse(gpa, ".{ .input = .{ .pointer = .{ .accel_profile = .custom } } }", &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "accel_curve") != null);
    gpa.free(report.?);
    report = null;

    try std.testing.expect(try parse(gpa,
        \\.{ .input = .{ .pointer = .{ .accel_profile = .custom, .accel_curve = .{ .max_speed = -1 } } } }
    , &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "max_speed") != null);
}

test "keyboard names parse, and the first matching device wins" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .input = .{ .keyboard = .{
        \\    .layout = "us",
        \\    .options = "ctrl:swapcaps",
        \\    .devices = .{
        \\        .{ .name = "*Ducky*", .layout = "se", .variant = "nodeadkeys" },
        \\        .{ .name = "*", .options = "caps:escape" },
        \\    },
        \\} } }
    , &report) orelse {
        std.debug.print("{s}\n", .{report.?});
        return error.TestUnexpectedResult;
    });
    defer loaded.deinit();

    const kb = loaded.config.input.keyboard;
    try std.testing.expect(kb.configured());
    try std.testing.expectEqual(@as(Keyboard.Source, 0), kb.pick("Ducky One 3"));
    try std.testing.expectEqual(@as(Keyboard.Source, 1), kb.pick("AT Translated Set 2"));
    try std.testing.expectEqual(@as(Keyboard.Source, null), kb.pick(null));

    const top = kb.namesFor(null);
    try std.testing.expectEqualStrings("us", top.layout.?);
    try std.testing.expectEqualStrings("ctrl:swapcaps", top.options.?);

    // A device entry replaces the top-level names, nothing is merged.
    const ducky = kb.namesFor(0);
    try std.testing.expectEqualStrings("se", ducky.layout.?);
    try std.testing.expect(ducky.options == null);

    var buf: [128]u8 = undefined;
    const shown = try std.fmt.bufPrint(&buf, "{f}", .{ducky});
    try std.testing.expectEqualStrings("layout \"se\", variant \"nodeadkeys\"", shown);
    try std.testing.expectEqualStrings("defaults", try std.fmt.bufPrint(&buf, "{f}", .{Keyboard.Names{}}));
}

test "an empty keyboard section leaves keymaps alone" {
    const kb: Keyboard = .{};
    try std.testing.expect(!kb.configured());
}

test "a keymap that cannot compile is a config error" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa,
        \\.{ .input = .{ .keyboard = .{ .devices = .{ .{ .name = "x", .layout = "no-such-layout" } } } } }
    , &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "input.keyboard.devices[0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "no-such-layout") != null);
}

test "repeat_rate is repeats per second" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa, ".{ .input = .{ .repeat_rate = 1001 } }", &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "repeat_rate") != null);
}

test "strings are owned by the arena" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .on_error = .{ "notify-send", "delta" } }
    , &report)).?;
    defer loaded.deinit();

    try std.testing.expectEqualStrings("notify-send", loaded.config.on_error.?[0]);
}

test "an unknown field names itself" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa, ".{ .gaps_in = 4 }", &report) == null);

    try std.testing.expect(std.mem.indexOf(u8, report.?, "gaps_in") != null);
}

test "a syntax error reports a line" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa,
        \\.{
        \\    .gaps = .{ .between = 4 .edge = 8 },
        \\}
    , &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "2:") != null);
}

test "validation rejects what the type system cannot" {
    const gpa = std.testing.allocator;

    {
        var report: ?[]const u8 = null;
        defer if (report) |r| gpa.free(r);
        try std.testing.expect(try parse(gpa, ".{ .gaps = .{ .between = 7 } }", &report) == null);
        try std.testing.expect(std.mem.indexOf(u8, report.?, "even") != null);
    }
    {
        var report: ?[]const u8 = null;
        defer if (report) |r| gpa.free(r);
        try std.testing.expect(try parse(gpa, ".{ .layout = .{ .split_bias = 0 } }", &report) == null);
        try std.testing.expect(std.mem.indexOf(u8, report.?, "split_bias") != null);
    }
    {
        var report: ?[]const u8 = null;
        defer if (report) |r| gpa.free(r);
        try std.testing.expect(try parse(gpa, ".{ .gaps = .{ .between = true } }", &report) == null);
    }
}

test "bindings parse and resolve their keysyms" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{
        \\    .bindings = .{
        \\        .{ .mods = .{.super}, .keys = .{"Return"}, .action = .{ .spawn = .{"alacritty"} } },
        \\        .{ .mods = .{ .super, .shift }, .keys = .{"q"}, .action = .close },
        \\        .{ .keys = .{"F1"}, .action = .toggle_float },
        \\    },
        \\}
    , &report)).?;
    defer loaded.deinit();

    const bindings = loaded.config.bindings.?;
    try std.testing.expectEqual(@as(usize, 3), bindings.len);
    try std.testing.expectEqual(xkb.Keysym.Return, keysym(bindings[0].keys[0]).?);
    try std.testing.expectEqual(xkb.Keysym.q, keysym(bindings[1].keys[0]).?);
    try std.testing.expectEqual(xkb.Keysym.F1, keysym(bindings[2].keys[0]).?);
    try std.testing.expectEqual(@as(usize, 0), bindings[2].mods.len);
}

test "accent_color colors the border and drop preview unless they override it" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    const defaults: Config = .{};
    try std.testing.expectEqual(@as(u24, 0x4c7a5d), defaults.focusedBorder());
    try std.testing.expectEqual(@as(u24, 0x4c7a5d), defaults.dropPreviewColor());

    {
        var loaded = (try parse(gpa, ".{ .accent_color = 0x123456 }", &report)).?;
        defer loaded.deinit();
        try std.testing.expectEqual(@as(u24, 0x123456), loaded.config.focusedBorder());
        try std.testing.expectEqual(@as(u24, 0x123456), loaded.config.dropPreviewColor());
    }
    {
        var loaded = (try parse(gpa,
            \\.{ .accent_color = 0x123456, .border = .{ .focused = 0xabcdef } }
        , &report)).?;
        defer loaded.deinit();
        try std.testing.expectEqual(@as(u24, 0xabcdef), loaded.config.focusedBorder());
        try std.testing.expectEqual(@as(u24, 0x123456), loaded.config.dropPreviewColor());
    }
    {
        var loaded = (try parse(gpa,
            \\.{ .accent_color = 0x123456, .drop_preview = .{ .color = 0xfedcba } }
        , &report)).?;
        defer loaded.deinit();
        try std.testing.expectEqual(@as(u24, 0x123456), loaded.config.focusedBorder());
        try std.testing.expectEqual(@as(u24, 0xfedcba), loaded.config.dropPreviewColor());
    }
}

test ".mod stands for the configured modifier" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{
        \\    .modifier = .alt,
        \\    .bindings = .{ .{ .mods = .{ .mod, .shift }, .keys = .{"q"}, .action = .close } },
        \\}
    , &report)).?;
    defer loaded.deinit();

    const config = loaded.config;
    try std.testing.expectEqual(Modifier.alt, config.bindings.?[0].mods[0].resolve(config.modifier));
    try std.testing.expectEqual(Modifier.shift, config.bindings.?[0].mods[1].resolve(config.modifier));
    try std.testing.expectEqual(Modifier.super, (Config{}).modifier);

    try std.testing.expect(try parse(gpa, ".{ .modifier = .mod }", &report) == null);
    try std.testing.expect(std.mem.indexOf(u8, report.?, "modifier") != null);
}

test "an unknown key name is rejected by name" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa,
        \\.{ .bindings = .{ .{ .keys = .{"Retrun"}, .action = .close } } }
    , &report) == null);

    try std.testing.expect(std.mem.indexOf(u8, report.?, "Retrun") != null);
}

test "keysym names are case sensitive" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .bindings = .{
        \\    .{ .keys = .{"a"}, .action = .close },
        \\    .{ .keys = .{"A"}, .action = .close },
        \\} }
    , &report)).?;
    defer loaded.deinit();

    const bindings = loaded.config.bindings.?;
    try std.testing.expect(keysym(bindings[0].keys[0]).? != keysym(bindings[1].keys[0]).?);
}

test "no bindings and default bindings are different things" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var absent = (try parse(gpa, ".{}", &report)).?;
    defer absent.deinit();
    try std.testing.expect(absent.config.bindings == null);

    var empty = (try parse(gpa, ".{ .bindings = .{} }", &report)).?;
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.config.bindings.?.len);
}

test "a config that is not a struct is rejected" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    try std.testing.expect(try parse(gpa, "42", &report) == null);
    try std.testing.expect(report.?.len > 0);
}

test "a failed parse frees everything it allocated" {
    const gpa = std.testing.allocator;

    const broken = [_][:0]const u8{
        ".{ .unknown = 1 }",
        ".{ .gaps = .{ .between = 7 } }",
        ".{ .gaps = .{ .between = 4 .edge = 8 } }",
        ".{ .bindings = .{ .{ .keys = .{\"Nope\"}, .action = .close } } }",
        ".{ .on_error = .{ \"notify-send\", \"x\" }, .unknown = 1 }",
        "42",
    };

    for (broken) |source| {
        var report: ?[]const u8 = null;
        defer if (report) |r| gpa.free(r);

        try std.testing.expect(try parse(gpa, source, &report) == null);
    }
}

test "a config with strings survives being freed" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{
        \\    .on_error = .{ "notify-send", "delta" },
        \\    .bindings = .{ .{ .keys = .{"Return"}, .action = .{ .spawn = .{"alacritty"} } } },
        \\}
    , &report)).?;
    loaded.deinit();
}

test "rules match on app_id, title and dialog" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{
        \\    .window_rules = .{
        \\        .{
        \\            .matches = .{ .{ .app_id = "vesktop" } },
        \\            .workspace = 4,
        \\        },
        \\        .{
        \\            .matches = .{ .{ .dialog = true } },
        \\            .float = true,
        \\            .warp = false,
        \\        },
        \\        .{
        \\            .matches = .{ .{ .app_id = "zen", .title = "*Picture-in-Picture*" } },
        \\            .float = true,
        \\        },
        \\    },
        \\}
    , &report)).?;
    defer loaded.deinit();

    const config = loaded.config;

    const vesktop = config.resolve(.{ .app_id = "vesktop", .title = "Discord", .dialog = false });
    try std.testing.expectEqual(@as(?u32, 4), vesktop.workspace);
    try std.testing.expectEqual(@as(?bool, null), vesktop.float);

    const dialog = config.resolve(.{ .app_id = "nautilus", .title = "Open File", .dialog = true });
    try std.testing.expectEqual(@as(?bool, true), dialog.float);
    try std.testing.expectEqual(@as(?bool, false), dialog.warp);

    // Both conditions in one Match must hold.
    const pip = config.resolve(.{ .app_id = "zen", .title = "Zen — Picture-in-Picture", .dialog = false });
    try std.testing.expectEqual(@as(?bool, true), pip.float);

    const plain = config.resolve(.{ .app_id = "zen", .title = "Zen Browser", .dialog = false });
    try std.testing.expectEqual(@as(?bool, null), plain.float);
}

test "later rules win, and excludes beat matches" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{
        \\    .window_rules = .{
        \\        .{ .matches = .{ .{ .dialog = true } }, .float = true },
        \\        .{
        \\            .matches = .{ .{ .app_id = "steam" } },
        \\            .excludes = .{ .{ .title = "Friends List" } },
        \\            .float = false,
        \\        },
        \\        .{ .excludes = .{ .{ .app_id = "zen" } }, .focused = true },
        \\    },
        \\}
    , &report)).?;
    defer loaded.deinit();

    const config = loaded.config;

    // The second rule overrides the first for a steam dialog.
    const steam = config.resolve(.{ .app_id = "steam", .title = "Settings", .dialog = true });
    try std.testing.expectEqual(@as(?bool, false), steam.float);

    // ...unless excluded, in which case only the first rule applied.
    const friends = config.resolve(.{ .app_id = "steam", .title = "Friends List", .dialog = true });
    try std.testing.expectEqual(@as(?bool, true), friends.float);

    // A rule with no matches applies to everything the excludes let through.
    try std.testing.expectEqual(
        @as(?bool, true),
        config.resolve(.{ .app_id = "foot", .title = "foot", .dialog = false }).focused,
    );
    try std.testing.expectEqual(
        @as(?bool, null),
        config.resolve(.{ .app_id = "zen", .title = "Zen", .dialog = false }).focused,
    );
}

test "dialogs float by default, and a rule can override that" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var empty = (try parse(gpa, ".{}", &report)).?;
    defer empty.deinit();

    const portal: Candidate = .{ .app_id = "xdg-desktop-portal-gtk", .title = "Open With…", .dialog = true };
    try std.testing.expectEqual(@as(?bool, true), empty.config.resolve(portal).float);
    try std.testing.expectEqual(
        @as(?bool, null),
        empty.config.resolve(.{ .app_id = "foot", .title = "foot", .dialog = false }).float,
    );

    var tiled = (try parse(gpa,
        \\.{ .window_rules = .{ .{ .matches = .{ .{ .app_id = "xdg-desktop-portal-gtk" } }, .float = false } } }
    , &report)).?;
    defer tiled.deinit();

    try std.testing.expectEqual(@as(?bool, false), tiled.config.resolve(portal).float);
}

test "a rename applies only outcomes that changed to a new opinion" {
    const none: Resolved = .{};

    // Late app id: the workspace rule starts matching.
    const late = Resolved.changed(none, .{ .workspace = 4 });
    try std.testing.expectEqual(@as(?u32, 4), late.workspace);
    try std.testing.expectEqual(@as(?bool, null), late.float);

    // Same outcome again (a title change within the same match): nothing.
    try std.testing.expectEqual(none, Resolved.changed(.{ .workspace = 4 }, .{ .workspace = 4 }));

    // The rule stops matching: nothing is undone.
    try std.testing.expectEqual(none, Resolved.changed(.{ .workspace = 4, .float = true }, none));

    // A different opinion is applied, false included.
    const flip = Resolved.changed(.{ .float = true, .workspace = 4 }, .{ .float = false, .workspace = 2 });
    try std.testing.expectEqual(@as(?bool, false), flip.float);
    try std.testing.expectEqual(@as(?u32, 2), flip.workspace);

    // Focus and warp only ever apply at map.
    try std.testing.expectEqual(none, Resolved.changed(none, .{ .focused = true, .warp = true }));
}

test "a window with no app id does not match a pattern for one" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    var loaded = (try parse(gpa,
        \\.{ .window_rules = .{ .{ .matches = .{ .{ .app_id = "*" } }, .float = true } } }
    , &report)).?;
    defer loaded.deinit();

    // Xwayland windows clear their app id, and "*" asks about a value that is
    // not there rather than about the empty string.
    try std.testing.expectEqual(
        @as(?bool, null),
        loaded.config.resolve(.{ .app_id = null, .title = "x", .dialog = false }).float,
    );
}

test "sameTheme compares the theme's text and size, not warp" {
    var name = "Adwaita".*;
    const a: Cursor = .{ .theme = "Adwaita", .warp = .none };
    try std.testing.expect(a.sameTheme(.{ .theme = &name, .warp = .focus }));
    try std.testing.expect(!a.sameTheme(.{ .theme = "Adwaita", .size = 32 }));
    try std.testing.expect(!a.sameTheme(.{ .theme = "Other" }));
    try std.testing.expect(!a.sameTheme(.{}));
    try std.testing.expect((Cursor{}).sameTheme(.{}));
}

test "the scratchpad's colors follow the focused border unless set" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    const defaults: Config = .{};
    const secondary = color.complement(0x4c7a5d);
    try std.testing.expectEqual(secondary, defaults.scratchpadBorder());
    try std.testing.expectEqual(color.shade(secondary), defaults.scratchpadDimColor());

    const Case = struct { [:0]const u8, u24, u24, u24 };
    for ([_]Case{
        .{ ".{}", secondary, secondary, color.shade(secondary) },
        .{
            ".{ .border = .{ .focused = 0x458588 } }",
            color.complement(0x458588),
            color.complement(0x458588),
            color.shade(color.complement(0x458588)),
        },
        .{ ".{ .secondary_color = 0x83a598 }", 0x83a598, 0x83a598, color.shade(0x83a598) },
        .{
            ".{ .border = .{ .scratchpad = 0xd79921 }, .scratchpad = .{ .dim_color = 0 } }",
            secondary,
            0xd79921,
            0x000000,
        },
    }) |case| {
        const source, const second, const border, const dim = case;
        var loaded = (try parse(gpa, source, &report)).?;
        defer loaded.deinit();
        try std.testing.expectEqual(second, loaded.config.secondaryColor());
        try std.testing.expectEqual(border, loaded.config.scratchpadBorder());
        try std.testing.expectEqual(dim, loaded.config.scratchpadDimColor());
    }
}

test "scratchpad.dim is an opacity" {
    const gpa = std.testing.allocator;
    for ([_][:0]const u8{
        ".{ .scratchpad = .{ .dim = 1.1 } }",
        ".{ .scratchpad = .{ .dim = -0.1 } }",
        ".{ .scratchpad = .{ .dim = nan } }",
    }) |source| {
        var report: ?[]const u8 = null;
        try std.testing.expect(try parse(gpa, source, &report) == null);
        defer gpa.free(report.?);
        try std.testing.expectStringStartsWith(report.?, "scratchpad.dim");
    }
    var report: ?[]const u8 = null;
    var off = (try parse(gpa, ".{ .scratchpad = .{ .dim = 0 } }", &report)).?;
    defer off.deinit();
    try std.testing.expectEqual(@as(f32, 0), off.config.scratchpad.dim);
}

test "notices are on by default and follow the window's border" {
    const gpa = std.testing.allocator;
    var report: ?[]const u8 = null;

    var loaded = (try parse(gpa, ".{ .border = .{ .focused = 0x83a598 } }", &report)).?;
    defer loaded.deinit();
    try std.testing.expect(loaded.config.notice.enabled and loaded.config.notice.copy);
    const border = loaded.config.focusedBorder();
    try std.testing.expectEqual(@as(u24, 0x83a598), loaded.config.noticeColor(border));
    try std.testing.expectEqual(@as(u24, 0x000000), loaded.config.noticeTextColor(border));

    var custom = (try parse(gpa, ".{ .notice = .{ .position = .top_left, .color = 0, .text_color = 0x123456 } }", &report)).?;
    defer custom.deinit();
    try std.testing.expectEqual(@as(u24, 0), custom.config.noticeColor(border));
    try std.testing.expectEqual(@as(u24, 0x123456), custom.config.noticeTextColor(border));
}

test "numbers that would overflow the layout are rejected" {
    const gpa = std.testing.allocator;
    for ([_][2][:0]const u8{
        .{ ".{ .border = .{ .width = 2147483647 } }", "border.width" },
        .{ ".{ .border = .{ .width = -1 } }", "border.width" },
        .{ ".{ .gaps = .{ .between = 1002 } }", "gaps.between" },
        .{ ".{ .gaps = .{ .bar = -8 } }", "gaps.bar" },
        .{ ".{ .layout = .{ .resize_step = 0 } }", "layout.resize_step" },
        .{ ".{ .animation = .{ .duration = 9223372036854775807 } }", "animation.duration" },
        .{ ".{ .animation = .{ .fade_duration = -1 } }", "animation.fade_duration" },
        .{ ".{ .input = .{ .drag_threshold = 50000 } }", "input.drag_threshold" },
        .{ ".{ .input = .{ .cursor = .{ .size = 0 } } }", "input.cursor.size" },
    }) |case| {
        var report: ?[]const u8 = null;
        try std.testing.expect(try parse(gpa, case[0], &report) == null);
        defer gpa.free(report.?);
        try std.testing.expectStringStartsWith(report.?, case[1]);
    }
}

test "an unusable notice is rejected" {
    const gpa = std.testing.allocator;
    for ([_][:0]const u8{
        ".{ .notice = .{ .duration = 0 } }",
        ".{ .notice = .{ .duration = 60001 } }",
        ".{ .notice = .{ .scale = 0 } }",
        ".{ .notice = .{ .flash_duration = 0 } }",
        ".{ .notice = .{ .flash_duration = 2001 } }",
        ".{ .notice = .{ .scale = 5 } }",
    }) |source| {
        var report: ?[]const u8 = null;
        try std.testing.expect(try parse(gpa, source, &report) == null);
        try std.testing.expect(std.mem.startsWith(u8, report.?, "notice."));
        gpa.free(report.?);
    }
}

const std = @import("std");
const wayland = @import("wayland");

const river = wayland.client.river;
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const fatal = std.process.fatal;

const wm = &@import("Delta.zig").instance;
const animation = @import("util/animation.zig");
const geom = @import("util/geom.zig");
const glob = @import("util/glob.zig");
const list = @import("util/list.zig");
const string = @import("util/string.zig");

const Overlay = @import("overlay.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");
const Workspace = @import("Workspace.zig");

const Output = @This();

obj: *river.OutputV1,
link: wl.list.Link,
removed: bool = false,

x: i32 = 0,
y: i32 = 0,
width: i32 = 0,
height: i32 = 0,

usable: ?geom.Rect = null,

workspace: *Workspace,

shell: ?*river.LayerShellOutputV1 = null,

name: ?[]const u8 = null,
wl_output: ?*wl.Output = null,
description: ?[]const u8 = null,
mode: ?Mode = null,
scale: i32 = 1,
transform: wl.Output.Transform = .normal,
capture_sessions: ?u32 = null,

/// 0 to 1: how far the wallpaper is dimmed for the scratchpad.
dim: animation.Fade = .{ .settled = 0 },
backdrop: ?Overlay = null,
backdrop_size: geom.Size = .zero,

pub const Mode = struct {
    width: i32,
    height: i32,
    refresh: i32,
};

pub fn create(river_output: *river.OutputV1) void {
    const output = wm.gpa.create(Output) catch fatal("Out of memory.", .{});
    const workspace = Workspace.firstUnmapped();

    output.* = .{
        .obj = river_output,
        .link = undefined,
        .workspace = workspace,
    };
    workspace.output = output;
    wm.ipc_dirty = true;

    output.obj.setListener(*Output, listener, output);
    wm.outputs.append(output);

    if (wm.layer_shell) |layer_shell| {
        const shell = layer_shell.getOutput(river_output) catch fatal("Out of memory.", .{});
        output.shell = shell;
        shell.setListener(*Output, shellListener, output);
    }
}

pub fn fromObj(obj: *river.OutputV1) *Output {
    return @ptrCast(@alignCast(obj.getUserData()));
}

pub fn maybeDestroy(output: *Output) void {
    if (!output.removed) return;
    wm.ipc_dirty = true;

    output.destroyBackdrop();

    output.workspace.output = null;

    if (wm.scratchpad.output == output) {
        wm.scratchpad.output = null;
        if (wm.scratchpad_open) {
            wm.scratchpad_open = false;
            wm.publishShowDesktop();
        }
    }

    var workspaces = wm.workspaces.iterator(.forward);
    while (workspaces.next()) |ws| {
        if (ws.last_output != output) continue;
        ws.last_output = null;
        ws.offset = .zero;
    }

    var seats = list.safeIterator(Seat, .link, &wm.seats);
    while (seats.next()) |seat| seat.forgetOutput(output);

    var windows = list.safeIterator(Window, .link, &wm.windows);
    while (windows.next()) |window| {
        switch (window.fullscreen_request) {
            .enter => |hint| if (hint == output) {
                window.fullscreen_request = .{ .enter = null };
            },
            else => {},
        }
        if (window.fullscreen != output and window.fullscreen_applied != output) continue;

        if (!wm.shutting_down) window.obj.informNotFullscreen();

        window.fullscreen = null;
        window.fullscreen_applied = null;
        window.slot = geom.Rect.zero;
        window.placed = null;
    }

    if (wm.default_output == output) wm.default_output = null;

    string.free(wm.gpa, &output.name);
    string.free(wm.gpa, &output.description);

    if (!wm.shutting_down) {
        if (output.wl_output) |obj| obj.release();
        if (output.shell) |shell| shell.destroy();
        output.obj.destroy();
    }

    output.link.remove();
    wm.gpa.destroy(output);
}

pub fn setWorkspace(output: *Output, target: *Workspace) void {
    if (output.workspace == target) return;

    const outgoing = output.workspace;
    wm.ipc_dirty = true;

    // Shown on another output: swap, so neither output is left without a
    // workspace and nothing points at one that may be freed later.
    if (target.output) |other| {
        swapFullscreen(target, other, output);
        swapFullscreen(outgoing, output, other);

        other.workspace = outgoing;
        outgoing.output = other;
        outgoing.last_output = null;
        outgoing.offset = .zero;

        output.workspace = target;
        target.output = output;
        target.last_output = null;
        target.offset = .zero;

        wm.dirty = true;
        return;
    }

    var sticky = list.safeIterator(Window, .workspace_link, &outgoing.windows);
    while (sticky.next()) |window| {
        if (window.sticky) window.setWorkspace(target);
    }

    outgoing.output = null;
    outgoing.last_output = if (outgoing.isEmpty()) null else output;

    output.workspace = target;
    target.output = output;
    target.last_output = null;

    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const curve = wm.config.animation.curve;
    const now = wm.instant();
    const w = output.width;

    if (duration > 0 and w > 0 and outgoing.last_output != null) {
        const slide_right = target.id > outgoing.id;
        const out_target_x: i32 = if (slide_right) -w else w;
        const in_start_x: i32 = if (slide_right) w else -w;

        outgoing.offset.retarget(.{ .x = out_target_x, .y = 0 }, now, duration, curve);

        target.offset = .{ .settled = .{ .x = in_start_x, .y = 0 } };
        target.offset.retarget(geom.Point.zero, now, duration, curve);
        wm.dirty = true;
    } else {
        outgoing.offset = .zero;
        target.offset = .zero;
    }
}

fn swapFullscreen(ws: *Workspace, from: *Output, to: *Output) void {
    var it = ws.windows.iterator(.forward);
    while (it.next()) |window| {
        if (window.fullscreen == from) window.fullscreen = to;
    }
}

// -- scratchpad dim ------------------------------------------------------

pub fn syncDim(output: *Output) void {
    const open = wm.scratchpad_open and wm.scratchpad.output == output;
    output.dim.retarget(if (open) 1 else 0, wm.instant(), dimDuration(), wm.config.animation.curve);
}

pub fn dimming(output: *const Output) bool {
    return !output.dim.done(wm.instant(), dimDuration());
}

pub fn drawDim(output: *Output) void {
    const dim = output.dim.at(wm.instant(), dimDuration(), wm.config.animation.curve);
    if (!output.dimming()) output.dim = .{ .settled = dim };

    const alpha = dim * wm.config.scratchpad.dim;
    if (alpha <= 0) return output.destroyBackdrop();

    if (output.backdrop == null) {
        if (wm.wlr_layer_shell == null or output.wl_output == null) return;
        output.backdrop = Overlay.createBackdrop(output) orelse return;
    }
    if (output.backdrop_size.eql(.zero)) return;
    output.backdrop.?.update(.zero, output.backdrop_size, Overlay.Color.rgba(wm.config.scratchpadDimColor(), alpha));
}

fn destroyBackdrop(output: *Output) void {
    if (output.backdrop) |*backdrop| backdrop.destroy();
    output.backdrop = null;
    output.backdrop_size = .zero;
}

pub fn backdropListener(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, output: *Output) void {
    switch (event) {
        .configure => |args| {
            layer_surface.ackConfigure(args.serial);
            output.backdrop_size = .{
                .width = geom.clampExtent(std.math.lossyCast(i32, args.width)),
                .height = geom.clampExtent(std.math.lossyCast(i32, args.height)),
            };
            wm.dirty = true;
        },
        // The output is going away.
        .closed => output.backdrop_size = .zero,
    }
}

fn dimDuration() i64 {
    return if (wm.config.animation.enabled) wm.config.animation.duration else 0;
}

// -- queries -------------------------------------------------------------

pub fn activeWorkspace(output: *Output) *Workspace {
    if (wm.scratchpad_open and wm.scratchpad.output == output) return &wm.scratchpad;
    return output.workspace;
}

pub fn rect(output: *const Output) geom.Rect {
    return .{
        .x = output.x,
        .y = output.y,
        .width = output.width,
        .height = output.height,
    };
}

pub fn usableArea(output: *const Output) geom.Rect {
    return output.usable orelse output.rect();
}

pub const Margins = struct {
    top: i32 = 0,
    bottom: i32 = 0,
    left: i32 = 0,
    right: i32 = 0,
};

pub fn layerMargins(output: *const Output) Margins {
    const usable = output.usableArea();
    const full = output.rect();
    return .{
        .top = usable.y - full.y,
        .bottom = (full.y + full.height) - (usable.y + usable.height),
        .left = usable.x - full.x,
        .right = (full.x + full.width) - (usable.x + usable.width),
    };
}

pub fn blockedEdges(output: *const Output) geom.Edges {
    const m = output.layerMargins();
    return .{ .top = m.top > 0, .bottom = m.bottom > 0, .left = m.left > 0, .right = m.right > 0 };
}

pub fn contains(output: *const Output, point: geom.Point) bool {
    return output.rect().contains(point);
}

/// The first output whose name matches the glob.
pub fn matching(pattern: []const u8) ?*Output {
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |output| {
        const name = output.name orelse continue;
        if (glob.match(pattern, name)) return output;
    }
    return null;
}

pub fn at(point: geom.Point) ?*Output {
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |output| {
        if (output.contains(point)) return output;
    }
    return null;
}

// -- listeners -----------------------------------------------------------

fn listener(_: *river.OutputV1, event: river.OutputV1.Event, output: *Output) void {
    switch (event) {
        .removed => output.removed = true,
        .position => |args| {
            output.x = args.x;
            output.y = args.y;
            wm.ipc_dirty = true;
        },
        .dimensions => |args| {
            output.width = args.width;
            output.height = args.height;
            wm.ipc_dirty = true;
        },

        .wl_output => |args| {
            const obj = wm.registry.bind(args.name, wl.Output, 4) catch
                fatal("Out of memory.", .{});

            output.wl_output = obj;
            obj.setListener(*Output, wlOutputListener, output);
            wm.ipc_dirty = true;
        },

        .capture_sessions => |args| output.capture_sessions = args.count,
    }
}

fn shellListener(
    _: *river.LayerShellOutputV1,
    event: river.LayerShellOutputV1.Event,
    output: *Output,
) void {
    switch (event) {
        .non_exclusive_area => |args| {
            const usable: geom.Rect = .{ .x = args.x, .y = args.y, .width = args.width, .height = args.height };
            if (output.usable) |old| if (old.eql(usable)) return;
            output.usable = usable;
            wm.ipc_dirty = true;
        },
    }
}

fn wlOutputListener(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
    switch (event) {
        .geometry => |args| {
            output.transform = args.transform;
        },

        .description => |args| _ = string.replace(wm.gpa, &output.description, args.description) catch
            fatal("Out of memory.", .{}),

        .mode => |args| {
            if (!args.flags.current) return;

            output.mode = .{
                .width = args.width,
                .height = args.height,
                .refresh = args.refresh,
            };
        },

        .scale => |args| output.scale = args.factor,

        .name => |args| _ = string.replace(wm.gpa, &output.name, args.name) catch
            fatal("Out of memory.", .{}),

        .done => {
            wm.ipc_dirty = true;
            wm.dirty = true;
        },
    }
}

const std = @import("std");
const wayland = @import("wayland");

const wl = wayland.client.wl;
const fatal = std.process.fatal;

const wm = &@import("Delta.zig").instance;
const geom = @import("util/geom.zig");
const seatpick = @import("util/seatpick.zig");

const layouts = @import("layouts/layout.zig");
const rules = @import("layouts/rules.zig");
const animation = @import("util/animation.zig");

const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");

const Workspace = @This();

const log = std.log.scoped(.workspace);

id: Id,
link: wl.list.Link,

output: ?*Output = null,
last_output: ?*Output = null,
offset: animation.Lerp = .zero,

windows: wl.list.Head(Window, .workspace_link),
layout: layouts.Layout = .{ .dwindle = .{} },

pub const Id = u32;

pub fn getOrCreate(id: Id) *Workspace {
    var it = wm.workspaces.iterator(.forward);
    while (it.next()) |ws| {
        if (ws.id == id) return ws;
        if (ws.id > id) return insertBefore(&ws.link, id);
    }
    return insertBefore(&wm.workspaces.link, id);
}

pub fn find(id: Id) ?*Workspace {
    var it = wm.workspaces.iterator(.forward);
    while (it.next()) |ws| {
        if (ws.id == id) return ws;
        if (ws.id > id) return null;
    }
    return null;
}

pub fn firstUnmapped() *Workspace {
    var id: Id = 1;
    var it = wm.workspaces.iterator(.forward);
    while (it.next()) |ws| {
        if (ws.id > id) break;
        if (ws.id == id) {
            if (ws.output == null) return ws;
            id += 1;
        }
    }
    return getOrCreate(id);
}

pub fn forNewWindow() *Workspace {
    if (wm.activeSeat()) |seat| {
        if (seat.output) |output| return output.activeWorkspace();
    }
    if (wm.outputs.first()) |output| return output.workspace;
    return getOrCreate(1);
}

pub fn maybeDestroy(ws: *Workspace) void {
    if (ws.output != null) return;
    if (ws.animating()) return;
    if (!ws.isEmpty()) return;

    ws.destroy();
}

pub fn destroy(ws: *Workspace) void {
    wm.ipc_dirty = true;

    std.debug.assert(ws.layout.isEmpty());

    ws.link.remove();
    wm.gpa.destroy(ws);
}

fn insertBefore(before: *wl.list.Link, id: Id) *Workspace {
    const ws = wm.gpa.create(Workspace) catch fatal("Out of memory.", .{});
    ws.* = .{
        .id = id,
        .link = undefined,
        .windows = undefined,
    };
    ws.windows.init();

    before.prev.?.insert(&ws.link);
    wm.ipc_dirty = true;
    return ws;
}

pub fn arrange(ws: *Workspace, output: *const Output) void {
    const area = rules.workArea(output);
    ws.repairLayout();
    ws.layout.arrange(area, output.blockedEdges());

    var it = ws.windows.iterator(.forward);
    while (it.next()) |window| {
        if (window.float) window.applyFloat(area);
    }
}

fn repairLayout(ws: *Workspace) void {
    while (ws.strayLeaf()) |window| {
        log.err("layout repair: removing {s} from workspace {d} (float={}, elsewhere={})", .{
            window.identifier(),
            ws.id,
            window.float,
            window.workspace != ws,
        });
        ws.layout.remove(window);
    }

    var it = ws.windows.iterator(.forward);
    while (it.next()) |window| {
        if (window.float or ws.layout.contains(window)) continue;

        log.err("layout repair: {s} was missing from workspace {d}", .{ window.identifier(), ws.id });
        ws.layout.insert(window, null, null);
    }
}

fn strayLeaf(ws: *Workspace) ?*Window {
    const Search = struct {
        ws: *Workspace,
        found: ?*Window = null,

        fn visit(search: *@This(), window: *Window) void {
            if (search.found != null) return;
            if (window.float or window.workspace != search.ws) search.found = window;
        }
    };

    var search: Search = .{ .ws = ws };
    ws.layout.eachWindow(&search, Search.visit);
    return search.found;
}

pub fn raiseFloat(ws: *Workspace) void {
    var it = ws.windows.iterator(.forward);
    while (it.next()) |window| {
        if (window.float and window.visible()) window.node.placeTop();
    }
}

// -- queries -------------------------------------------------------------

pub fn isEmpty(ws: *const Workspace) bool {
    return ws.windows.empty();
}

pub fn lastFocusable(ws: *Workspace) ?*Window {
    var it = ws.windows.iterator(.reverse);
    while (it.next()) |window| {
        if (!window.unfocusable()) return window;
    }
    return null;
}

pub fn visible(ws: *const Workspace) bool {
    return ws.output != null or ws.animating();
}

pub fn settle(ws: *Workspace) void {
    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const now = wm.instant();

    if (!ws.offset.done(now, duration)) {
        if (ws.offset == .moving) {
            std.debug.assert(now.since(ws.offset.moving.start) < duration * 4 * std.time.us_per_ms);
        }
        return;
    }

    ws.offset.settle();
    if (ws.output == null) ws.last_output = null;
}

pub fn animating(ws: *const Workspace) bool {
    if (!wm.config.animation.enabled) return false;
    return !ws.offset.done(wm.instant(), wm.config.animation.duration);
}

pub fn fullscreenWindow(ws: *Workspace) ?*Window {
    var it = ws.windows.iterator(.reverse);
    while (it.next()) |window| {
        if (window.fullscreen != null and !window.unfocusable()) return window;
    }
    return null;
}

pub fn windowAt(ws: *Workspace, point: geom.Point) ?*Window {
    const o = ws.origin() orelse return null;
    const local: geom.Point = .{ .x = point.x - o.x, .y = point.y - o.y };

    if (ws.fullscreenWindow()) |window| return window;

    var it = ws.windows.iterator(.reverse);
    while (it.next()) |window| {
        if (!window.float or !window.visible() or window.unfocusable()) continue;
        if (window.frame().contains(local)) return window;
    }

    if (!ws.layout.area().contains(local)) return null;
    return ws.layout.windowAt(local);
}

pub fn origin(ws: *const Workspace) ?geom.Point {
    const output = ws.output orelse ws.last_output orelse return null;
    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const now = wm.instant();
    const off = ws.offset.at(now, duration, wm.config.animation.curve);

    return .{ .x = output.x + off.x, .y = output.y + off.y };
}

pub fn cursor(ws: *Workspace) ?geom.Point {
    const output = ws.output orelse ws.last_output orelse return null;
    const topleft = ws.origin() orelse return null;
    const bounds = output.rect();

    if (wm.activeSeat()) |seat| {
        if (seatpick.pointerWithin(seat.pointer_known, seat.pointer, bounds, topleft)) |p| return p;
    }

    var it = wm.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (seatpick.pointerWithin(seat.pointer_known, seat.pointer, bounds, topleft)) |p| return p;
    }

    return null;
}

pub fn windowInDirection(ws: *Workspace, from: *Window, dir: geom.Direction) ?*Window {
    const a = from.slot;
    if (a.width == 0) return null;

    var nearest: i32 = std.math.maxInt(i32);
    var it = ws.windows.iterator(.forward);
    while (it.next()) |other| {
        if (other == from or other.slot.width == 0 or other.unfocusable()) continue;
        const r = rules.reach(a, other.slot, dir) orelse continue;
        nearest = @min(nearest, r.gap);
    }
    if (nearest == std.math.maxInt(i32)) return null;

    var best: ?*Window = null;
    var best_score: ?rules.Directional = null;
    it = ws.windows.iterator(.forward);
    while (it.next()) |other| {
        if (other == from or other.slot.width == 0 or other.unfocusable()) continue;
        const r = rules.reach(a, other.slot, dir) orelse continue;
        const score: rules.Directional = .{ .reach = r, .serial = other.focus_serial };
        if (rules.preferDirectional(score, best_score, nearest, rules.between())) {
            best = other;
            best_score = score;
        }
    }
    return best;
}

const std = @import("std");
const wayland = @import("wayland");

const river = wayland.client.river;
const wl = wayland.client.wl;
const fatal = std.process.fatal;

const wm = &@import("Delta.zig").instance;
const color = @import("util/color.zig");
const geom = @import("util/geom.zig");
const list = @import("util/list.zig");
const string = @import("util/string.zig");
const animation = @import("util/animation.zig");
const seatpick = @import("util/seatpick.zig");
const spawnorigin = @import("util/spawnorigin.zig");

const layouts = @import("layouts/layout.zig");
const rules = @import("layouts/rules.zig");

const Config = @import("Config.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Workspace = @import("Workspace.zig");
const Notice = @import("Notice.zig");
const Overlay = @import("overlay.zig");

const log = std.log.scoped(.window);

const Window = @This();

obj: *river.WindowV1,
node: *river.NodeV1,
link: wl.list.Link,
workspace_link: wl.list.Link,

new: bool = true,
closed: bool = false,

workspace: ?*Workspace = null,
parent: ?*Window = null,

x: i32 = 0,
y: i32 = 0,
width: i32 = 0,
height: i32 = 0,

slot: geom.Rect = geom.Rect.zero,
tile: layouts.Tile = .none,
limits: rules.Limits = .{},

placed: ?geom.Point = null,
clip_applied: geom.Rect = geom.Rect.zero,
motion: animation.Lerp = .zero,
snap_position: bool = false,
desktop_offset: animation.Lerp = .zero,
desktop_enter: bool = false,
pending_move: ?Destination = null,
scratch_home: ?Workspace.Id = null,
bounds: geom.Size = geom.Size.zero,
fade: ?Overlay = null,
drop_preview: ?Overlay = null,
drop_rect: geom.Rect = geom.Rect.zero,
drop_alpha: animation.Fade = .{ .settled = 0 },
notice: ?*Notice = null,
flash: animation.Fade = .{ .settled = 0 },
stashed: bool = false,
sticky: bool = false,
fade_alpha: animation.Fade = .{ .settled = 0 },
pending_fade: bool = true,
proposed: geom.Size = geom.Size.zero,
awaiting_size: bool = false,
refitted: bool = false,
tiled: ?rules.Edges = null,
decorated_focused: ?bool = null,
border_focus: animation.Fade = .{ .settled = 0 },
border_color_applied: ?color.Color = null,
border_width_applied: i32 = 0,
border_edges: rules.Edges = rules.all_edges,
border_edges_applied: rules.Edges = rules.all_edges,
csd_applied: ?bool = null,
hidden: bool = false,
resizing: bool = false,
tiled_informed: bool = false,
float: bool = false,
float_box: geom.Rect = geom.Rect.zero,
resize_anchor: rules.Edges = .{},

ruled: Config.Resolved = .{},
rules_stale: bool = false,
manual: Manual = .{},

identifier_buf: [32]u8 = undefined,
identifier_len: u8 = 0,
app_id: ?[]const u8 = null,
title: ?[]const u8 = null,
pid: ?i32 = null,
spawn_token: ?u32 = null,
handoff: ?u32 = null,
mapped_at: ?i64 = null,
interacted: bool = false,
managed: u64 = 0,

decoration_hint: ?river.WindowV1.DecorationHint = null,
presentation_hint: ?river.OutputV1.PresentationMode = null,
capture_sessions: ?u32 = null,

overshoot: geom.Size = geom.Size.zero,

focus_count: u8 = 0,
focus_serial: u64 = 0,

fullscreen: ?*Output = null,
fullscreen_applied: ?*Output = null,
fullscreen_deferred: bool = false,
fullscreen_request: FullscreenRequest = .none,
pointer_request: PointerRequest = .none,

pub const Destination = union(enum) {
    scratchpad,
    workspace: Workspace.Id,

    pub fn resolve(dest: Destination) *Workspace {
        return switch (dest) {
            .scratchpad => &wm.scratchpad,
            .workspace => |id| Workspace.getOrCreate(id),
        };
    }
};

pub const Manual = struct {
    float: bool = false,
    workspace: bool = false,
    fullscreen: bool = false,
    sticky: bool = false,
};

pub const FullscreenRequest = union(enum) {
    none,
    enter: ?*Output,
    exit,
};

pub const PointerRequest = union(enum) {
    none,
    move: struct { seat: *Seat },
    resize: struct { seat: *Seat, edges: ?rules.Edges },
};

pub fn identifier(window: *const Window) []const u8 {
    return window.identifier_buf[0..window.identifier_len];
}

pub const capabilities: river.WindowV1.Capabilities = .{
    .window_menu = false,
    .maximize = false,
    .minimize = false,
    .fullscreen = true,
};

pub fn create(river_window: *river.WindowV1) void {
    const window = wm.gpa.create(Window) catch fatal("Out of memory.", .{});
    window.* = .{
        .obj = river_window,
        .node = river_window.getNode() catch fatal("Unable to obtain Window's Node.", .{}),
        .link = undefined,
        .workspace_link = undefined,
    };
    window.obj.setListener(*Window, listener, window);
    wm.windows.append(window);
    wm.ipc_dirty = true;
    window.pending_fade = true;
    window.fade_alpha = .{ .settled = 1 };
}

pub fn fromObj(obj: *river.WindowV1) *Window {
    return @ptrCast(@alignCast(obj.getUserData()));
}

pub fn maybeDestroy(window: *Window) void {
    if (!window.closed) return;
    wm.ipc_dirty = true;

    if (window.fade) |*fade| fade.destroy();
    window.fade = null;
    window.destroyDropPreview();
    window.destroyNotice();
    wm.clipboard_read.forgetWindow(window);

    // A hand-off only when the process is going away: an app that keeps
    // other windows open isn't handing over to anything.
    const handoff: ?HandOff =
        if (window.spawn_token) |token| blk: {
            const rearm = if (window.pid) |pid| window.establishedSince(pid) == null else true;
            const target = wm.spawn_origins.release(token, wm.millis(), wm.config.spawn.origin_timeout_ms, rearm) orelse
                break :blk null;
            break :blk .{ .token = token, .target = target, .from = window.homeId() };
        } else null;

    var seats = list.safeIterator(Seat, .link, &wm.seats);
    while (seats.next()) |seat| seat.forgetWindow(window);

    var others = list.safeIterator(Window, .link, &wm.windows);
    while (others.next()) |other| {
        if (other.parent == window) other.parent = null;
    }

    if (window.workspace) |ws| {
        ws.layout.remove(window);
        window.workspace_link.remove();
        window.workspace = null;
    }

    if (handoff) |h| wm.hand_offs.append(wm.gpa, h) catch std.process.fatal("Out of memory.", .{});

    string.free(wm.gpa, &window.app_id);
    string.free(wm.gpa, &window.title);

    window.obj.destroy();
    window.link.remove();
    wm.gpa.destroy(window);
}

fn initialWorkspace(window: *Window) *Workspace {
    if (window.parent) |parent| {
        if (parent.workspace) |ws| return ws;
    }
    if (window.spawnOrigin()) |ws| return ws;
    return Workspace.forNewWindow();
}

/// The workspace this window's spawn was launched from, if it is still
/// pending (the user may have switched away while the app started).
fn spawnOrigin(window: *Window) ?*Workspace {
    if (!wm.config.spawn.origin_workspace) return null;
    const pid = window.pid orelse return null;
    const match = wm.spawn_origins.lookup(pid, wm.millis(), window.establishedSince(pid), window.app_id) orelse return null;
    switch (match.action) {
        .place => window.spawn_token = match.token,
        .candidate => {
            window.handoff = match.token;
            log.debug("spawn origin: {s} is a hand-off candidate (via {t})", .{ window.identifier(), match.via });
            return null;
        },
        .ambiguous, .predates => {
            log.debug("spawn origin: {s} is {t} (via {t})", .{ window.identifier(), match.action, match.via });
            return null;
        },
    }

    const ws = switch (match.target) {
        .workspace => |id| Workspace.getOrCreate(id),
        .scratchpad => &wm.scratchpad,
    };
    // Workspace 0 is the scratchpad.
    log.debug("spawn origin: {s} -> workspace {d} (via {t})", .{ window.identifier(), ws.id, match.via });
    return ws;
}

/// `token`'s last window closed, on workspace `from`.
pub const HandOff = struct {
    token: u32,
    target: spawnorigin.Target,
    from: ?Workspace.Id,
};

/// Once every closed window is gone: this moves focus, which must not find one
/// of those, and raises, which reorders the list that they are reaped from.
pub fn handOff(h: HandOff) void {
    const id = switch (h.target) {
        .workspace => |id| id,
        // A scratchpad launch keeps its candidates where they mapped.
        .scratchpad => return,
    };
    const move = wm.config.spawn.origin_workspace and h.from == id;
    const now = wm.millis();

    var it = list.safeIterator(Window, .link, &wm.windows);
    while (it.next()) |other| {
        const pending = other.handoff orelse continue;
        if (pending != h.token) continue;
        other.handoff = null;

        if (!move or other.manual.workspace or other.interacted) continue;
        // Its process's windows are all new: an app that already had windows
        // before isn't the one taking over.
        const older = if (other.pid) |pid| other.establishedSince(pid) else null;
        const first = @min(other.mapped_at orelse now, older orelse now);
        if (now - first > wm.config.spawn.origin_timeout_ms) continue;
        const ws = other.workspace orelse continue;
        if (ws.id == id or ws == &wm.scratchpad) continue;

        log.debug("spawn origin: {s} handed off to workspace {d}", .{ other.identifier(), id });
        other.moveByRule(Workspace.getOrCreate(id));
        other.spawn_token = h.token;
        wm.spawn_origins.claim(h.token);
        it = list.safeIterator(Window, .link, &wm.windows); // it raised one
    }
}

pub fn setWorkspace(window: *Window, target: *Workspace) void {
    if (window.workspace == target) return;
    wm.ipc_dirty = true;

    if (window.workspace) |old| {
        old.layout.remove(window);
        window.workspace_link.remove();
    }

    const cursor = target.cursor();
    const pointed = if (cursor) |c| target.layout.windowAt(c) else null;
    const near = focusedTile(target) orelse pointed orelse lastTiled(target);

    window.workspace = target;
    target.windows.append(window);
    if (!window.float) target.layout.insert(window, near, cursor);
}

fn focusedTile(ws: *Workspace) ?*Window {
    const seat = wm.seatFor(ws) orelse return null;
    const window = seat.focused orelse return null;
    if (window.float or !ws.layout.contains(window)) return null;
    return window;
}

fn lastTiled(ws: *Workspace) ?*Window {
    var it = ws.windows.iterator(.reverse);
    while (it.next()) |w| {
        if (!w.float and ws.layout.contains(w)) return w;
    }
    return null;
}

pub fn placeAt(window: *Window, x: i32, y: i32) void {
    window.x = x;
    window.y = y;
    window.motion = .{ .settled = .{ .x = x, .y = y } };
}

pub fn setPosition(window: *Window, x: i32, y: i32) void {
    window.x = x;
    window.y = y;

    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;

    window.motion.retarget(
        .{ .x = x, .y = y },
        wm.instant(),
        duration,
        wm.config.animation.curve,
    );
    wm.dirty = true;
}

pub fn syncPosition(window: *Window) void {
    const ws = window.workspace orelse return;
    const origin = if (window.sticky and ws.output != null)
        geom.Point{ .x = ws.output.?.x, .y = ws.output.?.y }
    else
        ws.origin() orelse return;

    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const now = wm.instant();

    const local = window.motion.at(now, duration, wm.config.animation.curve);
    const desktop = window.desktop_offset.at(now, duration, wm.config.animation.curve);

    if (window.motion.done(now, duration)) window.motion.settle();
    if (window.desktop_offset.done(now, duration)) window.desktop_offset.settle();

    const anchor = window.anchorOffset();
    const at: geom.Point = .{
        .x = origin.x + local.x + desktop.x + anchor.x,
        .y = origin.y + local.y + desktop.y + anchor.y,
    };

    const home = ws.output orelse ws.last_output;
    const sliding = home != null and
        (origin.x != home.?.x or origin.y != home.?.y or !desktop.eql(geom.Point.zero));
    // A layout that keeps tiles partly off-screen at rest (scrolling) needs
    // the clip without a slide too.
    const offscreen = !window.float and ws.layout.clipsAtRest();
    const clip = (sliding or offscreen) and home != null and window.spillsOntoOtherOutput(at, home.?);
    window.syncClip(if (clip) home.?.rect().translate(-at.x, -at.y) else geom.Rect.zero);

    if (window.placed) |last| {
        if (last.eql(at)) return;
    }

    window.node.setPosition(at.x, at.y);
    window.placed = at;
}

fn spillsOntoOtherOutput(window: *const Window, at: geom.Point, home: *const Output) bool {
    const border = rules.borderWidth();
    const extent: geom.Rect = .{
        .x = at.x - border,
        .y = at.y - border,
        .width = @max(window.width, window.slot.width) + 2 * border,
        .height = @max(window.height, window.slot.height) + 2 * border,
    };

    var it = wm.outputs.iterator(.forward);
    while (it.next()) |output| {
        if (output == home) continue;
        if (output.rect().intersects(extent)) return true;
    }
    return false;
}

fn syncClip(window: *Window, clip: geom.Rect) void {
    if (window.clip_applied.eql(clip)) return;
    window.obj.setClipBox(clip.x, clip.y, clip.width, clip.height);
    window.clip_applied = clip;
}

fn anchorOffset(window: *const Window) geom.Point {
    if (!window.float or window.fullscreen != null) return geom.Point.zero;
    if (!window.sized() or window.slot.width <= 0) return geom.Point.zero;

    return .{
        .x = if (window.resize_anchor.left) window.slot.width - window.width else 0,
        .y = if (window.resize_anchor.top) window.slot.height - window.height else 0,
    };
}

pub fn syncFade(window: *Window) void {
    const fade = if (window.fade) |*f| f else return;

    const duration = wm.config.animation.fade_duration;
    const now = wm.instant();

    if (window.fade_alpha.done(now, duration)) {
        fade.destroy();
        window.fade = null;
        return;
    }

    const alpha = window.fade_alpha.at(now, duration, wm.config.animation.curve);
    fade.update(
        geom.Point.zero,
        window.slot.size(),
        Overlay.Color.rgba(wm.config.animation.fade_color, alpha),
    );
}

pub fn syncFadeState(window: *Window) void {
    if (!wm.config.animation.enabled) {
        if (window.fade) |*fade| {
            fade.destroy();
            window.fade = null;
        }
        window.pending_fade = false;
        return;
    }

    if (window.fade) |*fade| {
        if (window.fade_alpha.done(wm.instant(), wm.config.animation.fade_duration)) {
            fade.destroy();
            window.fade = null;
        }
    }

    window.beginFade();
}

pub fn fading(window: *const Window) bool {
    if (!window.pending_fade and window.fade == null) return false;
    if (!wm.config.animation.enabled) return false;
    if (!window.visible()) return false;
    if (wm.config.animation.fade_duration <= 0) return false;

    if (window.pending_fade) return window.slot.width > 0 and window.slot.height > 0;

    return !window.fade_alpha.done(wm.instant(), wm.config.animation.fade_duration);
}

fn beginFade(window: *Window) void {
    if (!wm.config.animation.enabled) {
        window.pending_fade = false;
        return;
    }

    if (!window.pending_fade) return;
    if (window.fade != null) return;
    if (!window.visible()) return;
    if (window.slot.width <= 0 or window.slot.height <= 0) return;

    const duration = wm.config.animation.fade_duration;
    if (duration <= 0) {
        window.pending_fade = false;
        return;
    }

    window.pending_fade = false;
    window.fade = Overlay.create(window) orelse return;

    window.fade_alpha = .{ .moving = .{
        .from = 1,
        .to = 0,
        .start = wm.instant(),
    } };
}

pub fn newestAnimationStart(window: *const Window) ?animation.Instant {
    var newest: ?animation.Instant = null;
    const starts = [_]?animation.Instant{
        window.motion.startedAt(),
        window.desktop_offset.startedAt(),
        window.drop_alpha.startedAt(),
        window.border_focus.startedAt(),
        if (window.fade != null) window.fade_alpha.startedAt() else null,
        if (window.notice) |notice| notice.alpha.startedAt() else null,
        window.flash.startedAt(),
    };
    for (starts) |start| {
        const s = start orelse continue;
        if (newest == null or s.since(newest.?) > 0) newest = s;
    }
    return newest;
}

fn still(window: *const Window) bool {
    return window.pending_move == null and window.motion == .settled and
        window.desktop_offset == .settled and window.drop_alpha == .settled and
        window.border_focus == .settled and window.flash == .settled and
        (window.notice == null or window.notice.?.alpha == .settled);
}

pub fn animating(window: *const Window) bool {
    if (window.still()) return false;
    if (!wm.config.animation.enabled) return false;
    if (!window.visible()) return false;

    const duration = wm.config.animation.duration;
    if (window.pending_move != null) return true;
    if (!window.motion.done(wm.instant(), duration)) return true;
    if (!window.desktop_offset.done(wm.instant(), duration)) return true;
    if (!window.drop_alpha.done(wm.instant(), duration)) return true;
    if (!window.flash.done(wm.instant(), wm.config.notice.flash_duration)) return true;
    if (window.notice) |notice| {
        if (!notice.alpha.done(wm.instant(), duration)) return true;
    }
    return !window.border_focus.done(wm.instant(), duration);
}

fn syncBounds(window: *Window) void {
    const output = window.currentOutput() orelse return;
    if (output.width <= 0 or output.height <= 0) return;
    const area = rules.workArea(output);
    const border = 2 * rules.borderWidth();
    const wanted: geom.Size = .{
        .width = @max(1, area.width - border),
        .height = @max(1, area.height - border),
    };

    if (wanted.eql(window.bounds)) return;

    window.obj.setDimensionBounds(wanted.width, wanted.height);
    window.bounds = wanted;
}

/// Fades the preview in at `rect` (layout coordinates); a new rect while it
/// is shown moves it without restarting the fade.
pub fn showDropPreview(window: *Window, rect: geom.Rect) void {
    if (window.drop_preview == null) {
        window.drop_preview = Overlay.create(window) orelse return;
        window.drop_alpha = .{ .settled = 0 };
    }
    window.drop_rect = rect;
    window.drop_alpha.retarget(1, wm.instant(), animationDuration(), wm.config.animation.curve);
}

/// Fades the preview out; `syncDropPreview` destroys it once invisible.
pub fn hideDropPreview(window: *Window) void {
    if (window.drop_preview == null) return;
    window.drop_alpha.retarget(0, wm.instant(), animationDuration(), wm.config.animation.curve);
}

pub fn destroyDropPreview(window: *Window) void {
    if (window.drop_preview) |*overlay| overlay.destroy();
    window.drop_preview = null;
    window.drop_alpha = .{ .settled = 0 };
}

/// Per frame. Offset by the window's current motion so the preview stays put
/// while the dropped window slides into it.
pub fn syncDropPreview(window: *Window) void {
    const overlay = if (window.drop_preview) |*o| o else return;

    const duration = animationDuration();
    const now = wm.instant();
    const curve = wm.config.animation.curve;

    const alpha = window.drop_alpha.at(now, duration, curve);
    if (window.drop_alpha.done(now, duration) and window.drop_alpha.goal() == 0) {
        window.destroyDropPreview();
        return;
    }

    const at = window.motion.at(now, duration, curve);
    overlay.update(
        .{ .x = window.drop_rect.x - at.x, .y = window.drop_rect.y - at.y },
        window.drop_rect.size(),
        Overlay.Color.rgba(wm.config.dropPreviewColor(), drop_preview_opacity * alpha),
    );
}

const drop_preview_opacity = 0.35;

pub fn showNotice(window: *Window, text: Notice.Text) bool {
    if (!wm.config.notice.enabled or text.len == 0) return false;
    if (window.closed or !window.visible() or !window.sized()) return false;

    if (window.notice == null) window.notice = Notice.create() orelse return false;
    const notice = window.notice.?;
    notice.text = text;
    notice.expires = wm.millis() + wm.config.notice.duration;
    notice.alpha.retarget(1, wm.instant(), animationDuration(), wm.config.animation.curve);
    if (wm.config.notice.flash and wm.config.animation.enabled) {
        window.flash = .{ .moving = .{ .from = 1, .to = 0, .start = wm.instant() } };
    }
    wm.dirty = true;
    return true;
}

fn flashAmount(window: *const Window) f32 {
    if (!wm.config.animation.enabled) return 0;
    return window.flash.at(wm.instant(), wm.config.notice.flash_duration, wm.config.animation.curve);
}

pub fn destroyNotice(window: *Window) void {
    if (window.notice) |notice| notice.destroy();
    window.notice = null;
}

pub fn noticeDeadline(window: *const Window) ?i64 {
    const notice = window.notice orelse return null;
    return if (notice.alpha.goal() == 0) null else notice.expires;
}

pub fn expireNotice(window: *Window, now: i64) void {
    const deadline = window.noticeDeadline() orelse return;
    if (now < deadline) return;
    window.notice.?.alpha.retarget(0, wm.instant(), animationDuration(), wm.config.animation.curve);
    wm.dirty = true;
}

pub fn syncNotice(window: *Window) void {
    const notice = window.notice orelse return;

    const duration = animationDuration();
    const now = wm.instant();
    const done = notice.alpha.done(now, duration);

    if (!wm.config.notice.enabled or !window.visible() or (done and notice.alpha.goal() == 0)) {
        window.destroyNotice();
        return;
    }

    const alpha = notice.alpha.at(now, duration, wm.config.animation.curve);
    if (done) notice.alpha = .{ .settled = alpha };

    const output = window.currentOutput();
    notice.draw(
        window,
        .{ .width = window.width, .height = window.height },
        if (output) |o| o.scale else 1,
        alpha,
        window.flashAmount(),
    );
}

fn animationDuration() i64 {
    return if (wm.config.animation.enabled) wm.config.animation.duration else 0;
}

pub fn bordered(window: *const Window) bool {
    return window.ruled.border orelse true;
}

pub fn applyPlacement(window: *Window, p: rules.Placement) void {
    if (window.float) return;

    window.apply(p);
}

pub fn applyFloat(window: *Window, area: geom.Rect) void {
    if (window.float_box.width == 0) {
        if (!window.sized()) {
            window.propose(geom.Size.zero);
            return;
        }
        window.float_box = window.initialFloatBox(area);
    }

    var p = rules.placeFloat(window.float_box, area, window.limits);
    if (!window.bordered()) p.borders = .{};
    window.apply(p);
}

/// The slot of a float with its border.
pub fn frame(window: *const Window) geom.Rect {
    return if (window.bordered()) window.slot.outset(rules.borderWidth()) else window.slot;
}

fn initialFloatBox(window: *const Window, area: geom.Rect) geom.Rect {
    const middle = middle: {
        const parent = window.parent orelse break :middle area.center();

        if (parent.slot.width == 0) break :middle area.center();
        break :middle parent.slot.center();
    };

    const natural: geom.Rect = .{
        .x = middle.x - @divTrunc(window.width, 2),
        .y = middle.y - @divTrunc(window.height, 2),
        .width = window.width,
        .height = window.height,
    };
    return rules.ruleBox(area, natural, window.ruled.size, window.ruled.position);
}

fn apply(window: *Window, p: rules.Placement) void {
    if (window.fullscreen != null) return;

    window.syncTiled();
    window.border_edges = p.borders;

    if (!p.content.size().eql(window.slot.size())) {
        window.overshoot = geom.Size.zero;
        window.refitted = false;
        window.propose(p.content.size());
        window.obj.setContentClipBox(0, 0, p.content.width, p.content.height);
    }

    const size_changed = !p.content.size().eql(window.slot.size());
    const origin_moved = p.content.x != window.slot.x or p.content.y != window.slot.y;

    const old = window.slot;
    window.slot = p.content;

    if (size_changed or origin_moved) {
        log.debug("apply {s}: {d}x{d}@{d},{d} -> {d}x{d}@{d},{d} size={} origin={}", .{
            window.identifier(),
            old.width,
            old.height,
            old.x,
            old.y,
            p.content.width,
            p.content.height,
            p.content.x,
            p.content.y,
            size_changed,
            origin_moved,
        });
    }

    if (window.placed == null or size_changed or window.snap_position) {
        window.placeInSlot(.immediate);
    } else if (origin_moved) {
        window.placeInSlot(.animated);
    }
    window.snap_position = false;
}

const Placement = enum { immediate, animated };

fn placeInSlot(window: *Window, how: Placement) void {
    switch (how) {
        .immediate => window.placeAt(window.slot.x, window.slot.y),
        .animated => window.setPosition(window.slot.x, window.slot.y),
    }
}

fn propose(window: *Window, size: geom.Size) void {
    window.proposed = size;
    window.awaiting_size = true;
    window.obj.proposeDimensions(size.width, size.height);
}

fn syncTiled(window: *Window) void {
    if (window.tiled_informed) return;

    window.obj.setTiled(.{ .top = true, .bottom = true, .left = true, .right = true });
    window.tiled_informed = true;
}

fn currentOutput(window: *Window) ?*Output {
    const ws = window.workspace orelse return null;
    return ws.output;
}

pub fn toggleFullscreen(window: *Window) void {
    if (window.wantsFullscreen()) {
        window.fullscreen = null;
        window.fullscreen_deferred = false;
    } else {
        window.fullscreen = window.currentOutput();
        window.fullscreen_deferred = window.fullscreen == null;
    }
    wm.ipc_dirty = true;
}

pub fn wantsFullscreen(window: *const Window) bool {
    return window.fullscreen != null or window.fullscreen_deferred;
}

fn syncFullscreen(window: *Window) void {
    if (window.fullscreen == window.fullscreen_applied) return;

    if (window.fullscreen) |output| {
        window.obj.fullscreen(output.obj);
        window.obj.informFullscreen();
        window.node.placeTop();
    } else {
        window.obj.exitFullscreen();
        window.obj.informNotFullscreen();

        window.slot = geom.Rect.zero;
        window.placed = null;
    }

    window.fullscreen_applied = window.fullscreen;
}

pub fn toggleFloat(window: *Window) void {
    window.setFloat(!window.float);
}

pub fn setFloat(window: *Window, on: bool) void {
    if (window.float == on) return;
    window.float = on;
    window.resize_anchor = .{};
    wm.ipc_dirty = true;

    const ws = window.workspace orelse return;

    if (on) {
        ws.layout.remove(window);

        // Rule geometry is applied by initialFloatBox() at arrange.
        const ruled = window.ruled.size != null or window.ruled.position != null;
        if (window.float_box.width == 0 and window.slot.width > 0 and !ruled) {
            window.float_box = window.slot;
        }
    } else {
        window.float_box = window.slot;

        const near = if (ws.cursor()) |c| ws.layout.windowAt(c) else null;
        ws.layout.insert(window, near, ws.cursor());
    }

    ws.raiseFloat();
}

pub fn retargetDesktopOffset(window: *Window, target: geom.Point) void {
    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    if (window.desktop_offset.goal().eql(target)) return;

    window.desktop_offset.retarget(target, wm.instant(), duration, wm.config.animation.curve);
    wm.dirty = true;
}

/// Hidden for the scratchpad (see `rules.scratchHidden`). Unlike the lock,
/// this also makes the window unfocusable.
pub fn scratchHidden(window: *const Window) bool {
    const ws = window.workspace orelse return window.pending_move != null;
    const place: rules.ScratchPlace = if (ws == &wm.scratchpad)
        .inside
    else if (wm.scratchpad_open and wm.scratchpad.output != null and ws == wm.scratchpad.output.?.workspace)
        .covered
    else
        .elsewhere;
    return rules.scratchHidden(wm.scratchpad_open, place, window.pending_move != null);
}

pub fn desktopHidden(window: *const Window) bool {
    return wm.hide_all or window.unfocusable();
}

/// Hidden by delta (scratchpad slide, pending move, toggle_app), so it may
/// not take focus. The lock is not in here.
pub fn unfocusable(window: *const Window) bool {
    return window.stashed or window.scratchHidden();
}

pub fn setSticky(window: *Window, on: bool) void {
    if (window.sticky == on) return;
    window.sticky = on;
    if (on) window.setFloat(true);
    wm.ipc_dirty = true;
}

fn escapeOffset(window: *Window) ?geom.Point {
    if (window.fullscreen != null) return null;
    if (!window.visible()) return null;

    const ws = window.workspace orelse return null;
    const output = ws.output orelse ws.last_output orelse return null;
    const blocked = output.blockedEdges();
    const box = if (window.slot.width > 0) window.slot else window.float_box;
    const escape = if (!window.float) ws.layout.escapeDirection(window, blocked) else null;

    const dir = rules.showDesktopDirection(window.float, escape, box, output, blocked);
    const distance = rules.desktopClearance(box, dir, output);
    return dir.delta(distance);
}

pub fn syncDesktopHidden(window: *Window) void {
    const enter = window.desktop_enter;
    window.desktop_enter = false;
    const zero = geom.Point.zero;

    if (window.desktopHidden()) {
        if (!window.desktop_offset.goal().eql(zero)) return;
        if (window.escapeOffset()) |off| window.retargetDesktopOffset(off);
        return;
    }

    const away = window.desktop_offset == .settled and !window.desktop_offset.goal().eql(zero);
    if (enter or away) {
        if (window.escapeOffset()) |off| {
            window.motion.settle();
            window.desktop_offset = .{ .settled = off };
        }
    }
    window.retargetDesktopOffset(zero);
}

pub fn moveTo(window: *Window, dest: Destination) void {
    window.pending_move = null;
    const target = dest.resolve();

    const shown = switch (dest) {
        .scratchpad => wm.scratchpad_open and wm.scratchpad.output != null,
        .workspace => target.output != null and
            !(wm.scratchpad_open and wm.scratchpad.output == target.output),
    };
    if (shown or !wm.config.animation.enabled or !window.visible()) {
        window.setWorkspace(target);
        return;
    }

    window.pending_move = dest;
    wm.dirty = true;
}

pub fn finishMove(window: *Window) void {
    const dest = window.pending_move orelse return;
    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const slid = !window.desktop_offset.goal().eql(geom.Point.zero) and
        window.desktop_offset.done(wm.instant(), duration);
    if (!slid and window.escapeOffset() != null) return;

    window.pending_move = null;
    window.setWorkspace(dest.resolve());
    wm.dirty = true;
}

pub fn moveFloat(window: *Window, dx: i32, dy: i32) void {
    window.float_box.x += dx;
    window.float_box.y += dy;
    window.snap_position = true;
}

pub fn resizeFloat(window: *Window, dx: i32, dy: i32) void {
    if (window.float_box.width == 0) return;

    window.resize_anchor = .{};
    window.float_box = rules.resizeBox(
        window.float_box,
        dx,
        dy,
        .{ .right = true, .bottom = true },
        window.limits,
    );
}

fn syncResizing(window: *Window) void {
    var want = false;
    var seats = wm.seats.iterator(.forward);
    while (seats.next()) |seat| {
        switch (seat.op) {
            .resize => |args| if (args.window == window) {
                want = true;
            },
            else => {},
        }
    }

    if (want == window.resizing) return;

    if (want) window.obj.informResizeStart() else window.obj.informResizeEnd();
    window.resizing = want;

    log.debug("resize {s}", .{if (want) "start" else "end"});
}

pub fn syncVisibility(window: *Window) void {
    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const slid_away = window.desktopHidden() and
        window.desktop_offset.done(wm.instant(), duration) and
        !window.desktop_offset.goal().eql(geom.Point.zero);
    const unplaced = window.fullscreen == null and (window.slot.width == 0 or window.slot.height == 0);
    const want_hidden = !window.visible() or unplaced or
        (window.fullscreen != null and window.unfocusable()) or slid_away;
    if (want_hidden == window.hidden) return;

    if (want_hidden) window.obj.hide() else window.obj.show();
    window.hidden = want_hidden;
}

pub fn sized(window: *const Window) bool {
    return window.width > 0 and window.height > 0;
}

pub fn syncSize(window: *Window) void {
    if (window.awaiting_size) return;

    const slot = window.slot.size();
    if (window.overfilled()) {
        window.refitted = true;
        window.overshoot = geom.Size.zero;
        window.propose(slot);
        return;
    }
    if (!window.short()) return;

    const more = rules.overshoot(slot, window.committed(), window.overshoot) orelse {
        if (!window.proposed.eql(slot)) window.propose(slot);
        return;
    };
    window.overshoot = more;

    const want: geom.Size = .{ .width = slot.width + more.width, .height = slot.height + more.height };
    if (!want.eql(window.proposed)) window.propose(want);
}

fn committed(window: *const Window) geom.Size {
    return .{ .width = window.width, .height = window.height };
}

fn short(window: *const Window) bool {
    if (window.fullscreen != null or !window.sized()) return false;
    if (window.slot.width == 0 or window.slot.height == 0) return false;
    return window.width < window.slot.width or window.height < window.slot.height;
}

fn overfilled(window: *const Window) bool {
    if (window.refitted or window.fullscreen != null or window.slot.width == 0) return false;
    if (window.overshoot.eql(geom.Size.zero)) return false;
    return window.committed().eql(window.proposed);
}

fn wantsMore(window: *const Window) bool {
    if (!window.short()) return false;
    const more = rules.overshoot(window.slot.size(), window.committed(), window.overshoot) orelse return false;
    return !more.eql(window.overshoot);
}

pub fn focused(window: *const Window) bool {
    return window.focus_count > 0;
}

/// The border color it has when focused.
pub fn focusColor(window: *const Window) u24 {
    return if (window.workspace == &wm.scratchpad) wm.config.scratchpadBorder() else wm.config.focusedBorder();
}

pub fn syncDecoration(window: *Window) void {
    const is_focused = window.focused();
    const target: f32 = if (is_focused) 1 else 0;
    const duration = if (wm.config.animation.enabled) wm.config.animation.duration else 0;
    const now = wm.instant();

    if (window.decorated_focused == null) {
        window.border_focus = .{ .settled = target };
    } else {
        window.border_focus.retarget(target, now, duration, wm.config.animation.curve);
    }
    window.decorated_focused = is_focused;

    const t = window.border_focus.at(now, duration, wm.config.animation.curve);
    if (window.border_focus.done(now, duration)) window.border_focus = .{ .settled = target };

    if (window.flash.done(now, wm.config.notice.flash_duration)) window.flash = .{ .settled = 0 };

    const c = color.flash(color.lerp(
        color.hex(wm.config.border.inactive),
        color.hex(window.focusColor()),
        t,
    ), window.flashAmount());

    const width = wm.config.border.width;
    const edges = window.border_edges;
    if (window.border_color_applied) |last| {
        if (color.eql(last, c) and window.border_width_applied == width and
            window.border_edges_applied.eql(edges)) return;
    }

    window.obj.setBorders(
        .{ .top = edges.top, .bottom = edges.bottom, .left = edges.left, .right = edges.right },
        width,
        c.r,
        c.g,
        c.b,
        c.a,
    );
    window.border_color_applied = c;
    window.border_width_applied = width;
    window.border_edges_applied = edges;
}

fn syncDecorationMode(window: *Window) void {
    const want_csd = window.decoration_hint == .only_supports_csd;
    if (window.csd_applied == want_csd) return;

    if (want_csd) window.obj.useCsd() else window.obj.useSsd();
    window.csd_applied = want_csd;
}

fn fixedSize(window: *const Window) bool {
    const min = window.limits.min;
    const max = window.limits.max;

    return min.width > 0 and min.width == max.width and
        min.height > 0 and min.height == max.height;
}

pub fn isDialog(window: *const Window) bool {
    return window.parent != null or window.fixedSize();
}

pub fn visible(window: *const Window) bool {
    const ws = window.workspace orelse return false;
    return ws.visible();
}

/// The workspace to send it back to from the scratchpad: none if it is
/// already there (its id 0 is no real workspace).
fn homeId(window: *const Window) ?Workspace.Id {
    const ws = window.workspace orelse return null;
    return if (ws == &wm.scratchpad) null else ws.id;
}

/// When the earliest other open window of `pid` mapped, if any.
fn establishedSince(window: *const Window, pid: i32) ?i64 {
    var since: ?i64 = null;
    var it = wm.windows.iterator(.forward);
    while (it.next()) |other| {
        if (other == window or other.closed) continue;
        if ((other.pid orelse continue) != pid) continue;
        const at = other.mapped_at orelse continue;
        since = if (since) |s| @min(s, at) else at;
    }
    return since;
}

pub fn manage(window: *Window) void {
    if (window.new) {
        window.new = false;
        window.mapped_at = wm.millis();

        window.obj.setCapabilities(capabilities);

        const applied = wm.config.resolve(window.candidate());
        window.ruled = applied;
        window.rules_stale = false;

        window.float = applied.float orelse false;
        if (applied.sticky orelse false) {
            window.sticky = true;
            window.float = true;
        }

        window.setWorkspace(if (applied.workspace) |id|
            Workspace.getOrCreate(id)
        else if (ruledOutput(applied)) |output|
            output.workspace
        else
            window.initialWorkspace());

        if (applied.scratchpad orelse false) {
            window.scratch_home = window.homeId();
            window.setWorkspace(&wm.scratchpad);
        }

        if (window.float) {
            if (window.workspace) |ws| ws.raiseFloat();
        }
        if (applied.fullscreen orelse false) window.toggleFullscreen();

        window.syncNewFocus(applied);

        log.debug("mapped {s} pid={?d} app_id={?s} title={?s} dialog={} min={d}x{d} max={d}x{d}", .{
            window.identifier(),
            window.pid,
            window.app_id,
            window.title,
            window.isDialog(),
            window.limits.min.width,
            window.limits.min.height,
            window.limits.max.width,
            window.limits.max.height,
        });
    } else if (window.rules_stale) {
        window.reapplyRules();
    }

    switch (window.pointer_request) {
        .none => {},
        .move => |args| if (window.visible()) args.seat.pointerMove(window),
        .resize => |args| if (window.visible()) args.seat.pointerResize(window, args.edges),
    }
    window.pointer_request = .none;

    switch (window.fullscreen_request) {
        .none => {},
        .enter => |hint| {
            window.fullscreen = hint orelse window.currentOutput();
            window.fullscreen_deferred = window.fullscreen == null;
            window.manual.fullscreen = true;
            wm.ipc_dirty = true;
        },
        .exit => {
            window.fullscreen = null;
            window.fullscreen_deferred = false;
            window.manual.fullscreen = true;
            wm.ipc_dirty = true;
        },
    }
    window.fullscreen_request = .none;
    if (window.fullscreen_deferred) {
        if (window.currentOutput()) |output| {
            window.fullscreen = output;
            window.fullscreen_deferred = false;
            wm.ipc_dirty = true;
        }
    }
    if (window.fullscreen) |fs| {
        if (window.currentOutput()) |output| if (output != fs) {
            window.fullscreen = output;
            wm.ipc_dirty = true;
        };
    }
    window.syncFullscreen();
    window.syncResizing();
    window.syncDecorationMode();
    window.syncVisibility();

    if (window.fullscreen != null) return;

    window.syncBounds();
}

fn candidate(window: *const Window) Config.Candidate {
    return .{
        .app_id = window.app_id,
        .title = window.title,
        .dialog = window.isDialog(),
    };
}

fn reapplyRules(window: *Window) void {
    window.rules_stale = false;

    const next = wm.config.resolve(window.candidate());
    var diff = Config.Resolved.changed(window.ruled, next);
    window.ruled = next;

    if (window.manual.workspace) diff.workspace = null;
    // Like toggle_float, no float changes while fullscreen.
    if (window.manual.float or window.fullscreen != null) diff.float = null;
    if (window.manual.fullscreen) diff.fullscreen = null;
    if (window.manual.sticky) diff.sticky = null;
    // Drop no-ops, so the log below shows only real changes.
    if (diff.workspace) |id| {
        if (window.workspace) |ws| {
            if (ws.id == id) diff.workspace = null;
        }
    }
    if (diff.float) |on| {
        if (window.float == on) diff.float = null;
    }
    if (diff.fullscreen) |on| {
        if (window.wantsFullscreen() == on) diff.fullscreen = null;
    }

    if (diff.scratchpad) |on| {
        const inside = window.workspace == &wm.scratchpad;
        if (!on or inside or window.manual.workspace) diff.scratchpad = null;
    }
    if (window.manual.workspace or diff.workspace != null or diff.scratchpad != null) diff.output = null;

    if (diff.scratchpad != null) {
        window.scratch_home = window.homeId();
        window.moveByRule(&wm.scratchpad);
    } else if (diff.workspace) |id| {
        window.moveByRule(Workspace.getOrCreate(id));
    } else if (ruledOutput(diff)) |output| {
        window.moveByRule(output.workspace);
    }
    if (diff.float) |on| {
        window.setFloat(on);
        // Not placed by the user: center it like a float at map
        // (initialFloatBox), not in the tile it briefly had.
        if (on) window.float_box = geom.Rect.zero;
    }
    if (diff.sticky) |on| {
        if (on and !window.sticky) window.setSticky(true);
    }
    if (diff.fullscreen != null) window.toggleFullscreen();

    if (!std.meta.eql(diff, Config.Resolved{})) {
        log.debug("rules {s} app_id={?s} title={?s}: workspace={?d} output={?s} scratchpad={?} float={?} fullscreen={?}", .{
            window.identifier(),
            window.app_id,
            window.title,
            diff.workspace,
            if (diff.output) |o| o.text else null,
            diff.scratchpad,
            diff.float,
            diff.fullscreen,
        });
    }
}

fn ruledOutput(applied: Config.Resolved) ?*Output {
    const pattern = applied.output orelse return null;
    return Output.matching(pattern.text);
}

fn moveByRule(window: *Window, target: *Workspace) void {
    if (window.workspace == target) return;
    window.setWorkspace(target);
    if (window.float) target.raiseFloat();

    var seats = list.safeIterator(Seat, .link, &wm.seats);
    while (seats.next()) |seat| {
        if (seat.focused != window or window.visible()) continue;
        seat.dropFocus();
        _ = seat.focus(null);
    }
}

/// The fullscreen window it opened behind. None for that window's own dialogs:
/// the app waits for those.
fn openedBehind(window: *const Window) ?*Window {
    if (window.fullscreen != null) return null;
    const ws = window.workspace orelse return null;
    const full = ws.fullscreenWindow() orelse return null;

    if (window.isDialog() and window.pid != null and window.pid == full.pid) return null;
    var parent = window.parent;
    // X11 clients can make a loop of parents.
    for (0..16) |_| {
        const p = parent orelse break;
        if (p == full) return null;
        parent = p.parent;
    }
    return full;
}

fn syncNewFocus(window: *Window, applied: Config.Resolved) void {
    const ws = window.workspace orelse return;
    const behind = if (applied.focused orelse false) null else window.openedBehind();
    if (behind) |full| {
        // Below it in raise order too, so coming back to the workspace
        // focuses the fullscreen window.
        window.workspace_link.remove();
        full.workspace_link.prev.?.insert(&window.workspace_link);
    }

    const seat = wm.seatFor(ws) orelse return;

    if (behind != null or !(applied.focused orelse wm.config.input.focus_new_windows)) {
        const previous = seat.focused orelse return;
        seat.dropFocus();
        _ = seat.focusNoRaise(previous);
        return;
    }

    if (!window.visible()) return;

    const warp = seatpick.spawnWarp(applied.warp, window.parent != null, seat.last_input == .keyboard);
    if (seat.focus(window) and warp and Seat.warpOnSpawn()) seat.warpTo(window);
}

fn listener(_: *river.WindowV1, event: river.WindowV1.Event, window: *Window) void {
    switch (event) {
        .closed => window.closed = true,

        .dimensions_hint => |args| {
            const was = window.isDialog();
            window.limits = .{
                .min = .{ .width = geom.clampExtent(args.min_width), .height = geom.clampExtent(args.min_height) },
                .max = .{ .width = geom.clampExtent(args.max_width), .height = geom.clampExtent(args.max_height) },
            };
            // GTK can send its fixed size after the first manage: re-resolve.
            if (window.isDialog() != was) {
                window.rules_stale = true;
                log.debug("dialog {s} -> {}", .{ window.identifier(), !was });
            }
        },

        .dimensions => |args| {
            const waiting = !window.sized() or (window.float and window.float_box.width == 0);

            window.width = geom.clampExtent(args.width);
            window.height = geom.clampExtent(args.height);
            window.awaiting_size = false;

            if (waiting or window.overfilled() or window.wantsMore()) wm.dirty = true;
        },

        .fullscreen_requested => |args| window.fullscreen_request = .{
            .enter = if (args.output) |o| Output.fromObj(o) else null,
        },

        .exit_fullscreen_requested => window.fullscreen_request = .exit,

        .pointer_move_requested => |args| if (args.seat) |seat| {
            window.pointer_request = .{ .move = .{
                .seat = Seat.fromObj(seat),
            } };
        },

        .pointer_resize_requested => |args| if (args.seat) |seat| {
            const e = args.edges;
            const edges: rules.Edges = .{ .top = e.top, .bottom = e.bottom, .left = e.left, .right = e.right };
            window.pointer_request = .{
                .resize = .{
                    .seat = Seat.fromObj(seat),
                    // river promises at least one edge: don't trust an empty one.
                    .edges = if (edges.eql(.{})) null else edges,
                },
            };
        },

        // TODO: touchscreen move/resize (v6)
        .touch_move_requested, .touch_resize_requested => {},

        .identifier => |args| window.setIdentifier(args.identifier),

        .parent => |args| {
            window.parent = if (args.parent) |p| fromObj(p) else null;
            window.rules_stale = true;
            log.debug("parent {s} -> {}", .{ window.identifier(), window.parent != null });
        },

        .app_id => |args| {
            if (string.replace(wm.gpa, &window.app_id, args.app_id) catch
                fatal("Out of memory.", .{}))
            {
                wm.ipc_dirty = true;
                window.rules_stale = true;
                log.debug("app_id {s} = {?s}", .{ window.identifier(), window.app_id });
            }
        },

        .title => |args| {
            if (string.replace(wm.gpa, &window.title, args.title) catch
                fatal("Out of memory.", .{}))
            {
                wm.ipc_dirty = true;
                window.rules_stale = true;
                log.debug("title {s} = {?s}", .{ window.identifier(), window.title });
            }
        },

        .unreliable_pid => |args| window.pid = args.unreliable_pid,

        .decoration_hint => |args| window.decoration_hint = args.hint,
        .presentation_hint => |args| window.presentation_hint = args.hint,
        .capture_sessions => |args| window.capture_sessions = args.count,

        else => {},
    }
}

fn setIdentifier(window: *Window, id: [*:0]const u8) void {
    const value = std.mem.sliceTo(id, 0);
    const len = @min(value.len, window.identifier_buf.len);

    @memcpy(window.identifier_buf[0..len], value[0..len]);
    window.identifier_len = @intCast(len);

    if (len != value.len) {
        log.warn("identifier truncated from {d} bytes: {s}", .{ value.len, window.identifier() });
    }
}

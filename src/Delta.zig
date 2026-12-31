const std = @import("std");
const wayland = @import("wayland");

const ext = wayland.client.ext;
const river = wayland.client.river;
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const zwlr = wayland.client.zwlr;

const list = @import("util/list.zig");
const geom = @import("util/geom.zig");
const spawnWith = @import("spawn.zig").spawnWith;
const notify = @import("notify.zig");
const snapshot = @import("ipc/snapshot.zig");
const protocol = @import("ipc/protocol.zig");

const Output = @import("Output.zig");
const OutputHead = @import("OutputHead.zig");
const Libinput = @import("Libinput.zig");
const Keyboard = @import("Keyboard.zig");
const ClipboardRead = @import("ClipboardRead.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");
const Workspace = @import("Workspace.zig");
const Config = @import("Config.zig");
const Server = @import("ipc/Server.zig");
const Overlay = @import("overlay.zig");
const Publisher = @import("ipc/Publisher.zig");
const Stats = @import("util/stats.zig");
const Instant = @import("util/animation.zig").Instant;
const spawnorigin = @import("util/spawnorigin.zig");

const Delta = @This();

const log = std.log.scoped(.default);

pub var instance: Delta = undefined;

gpa: std.mem.Allocator,
io: std.Io,

obj: *river.WindowManagerV1,
xkb_bindings: *river.XkbBindingsV1,
layer_shell: ?*river.LayerShellV1,
compositor: ?*wl.Compositor = null,
viewporter: ?*wp.Viewporter = null,
single_pixel: ?*wp.SinglePixelBufferManagerV1 = null,
wlr_layer_shell: ?*zwlr.LayerShellV1 = null,
shm: ?*wl.Shm = null,
data_control: ?*ext.DataControlManagerV1 = null,
clipboard_read: ClipboardRead = .{},
output_manager: ?*zwlr.OutputManagerV1 = null,
input_manager: ?*river.InputManagerV1 = null,
libinput_config: ?*river.LibinputConfigV1 = null,
locked_applied: ?bool = null,

outputs: wl.list.Head(Output, .link),
heads: wl.list.Head(OutputHead, .link),
libinput_devices: wl.list.Head(Libinput, .link),
input_devices: wl.list.Head(Libinput.InputDevice, .link),
keyboard: Keyboard.State = .{},
windows: wl.list.Head(Window, .link),
seats: wl.list.Head(Seat, .link),
active_seat: ?*Seat = null,
workspaces: wl.list.Head(Workspace, .link),
scratchpad: Workspace,
scratchpad_open: bool = false,

child_env: std.process.Environ.Map,
spawn_origins: spawnorigin.Registry = .{},
hand_offs: std.ArrayList(Window.HandOff) = .empty,
config: Config,
config_arena: std.heap.ArenaAllocator,
config_path: ?[]const u8 = null,
notify_socket: ?[]const u8 = null,

server: ?Server = null,
ipc_arena: std.heap.ArenaAllocator,
ipc_buf: std.ArrayList(u8) = .empty,
ipc_path: ?[]const u8 = null,
publisher: Publisher = .{},
ipc_reply: std.ArrayList(u8) = .empty,
ipc_dirty: bool = false,
registry: *wl.Registry,

default_output: ?*Output = null,

stop_deadline: ?i64 = null,
reload_deadline: ?i64 = null,

running: bool = true,
locked: bool = false,
notified: bool = false,
shutting_down: bool = false,

dirty: bool = false,
now: i64 = 0,
now_ns: i64 = 0,
hide_all: bool = false,
next_frame_ns: ?i64 = null,
animating_since: ?i64 = null,
last_anim_report: i64 = 0,

manage_count: u64 = 0,
focus_serial: u64 = 0,
render_count: u64 = 0,

stats: Stats = .{},

pub const stop_timeout_ms = 1000;
pub const reload_debounce_ms = 50;
pub const stuck_animation_ms = 5000;

pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    child_env: std.process.Environ.Map,
    loaded: Config.Loaded,
    config_path: ?[]const u8,
    notify_socket: ?[]const u8,
    ipc_path: ?[]const u8,
    registry: *wl.Registry,
    wm_obj: *river.WindowManagerV1,
    xkb_bindings_obj: *river.XkbBindingsV1,
    layer_shell_obj: ?*river.LayerShellV1,
    compositor_obj: ?*wl.Compositor,
    viewporter_obj: ?*wp.Viewporter,
    single_pixel_obj: ?*wp.SinglePixelBufferManagerV1,
) void {
    instance = .{
        .gpa = gpa,
        .io = io,
        .child_env = child_env,

        .config = loaded.config,
        .config_arena = loaded.arena,
        .config_path = config_path,

        .notify_socket = notify_socket,
        .ipc_path = ipc_path,
        .ipc_arena = .init(gpa),

        .registry = registry,
        .obj = wm_obj,
        .xkb_bindings = xkb_bindings_obj,
        .layer_shell = layer_shell_obj,
        .compositor = compositor_obj,
        .viewporter = viewporter_obj,
        .single_pixel = single_pixel_obj,

        .outputs = undefined,
        .heads = undefined,
        .libinput_devices = undefined,
        .input_devices = undefined,
        .windows = undefined,
        .seats = undefined,
        .workspaces = undefined,
        .scratchpad = .{ .id = 0, .link = undefined, .windows = undefined },
    };

    instance.tickClock();
    instance.stats.reset(Stats.now(io));
    instance.outputs.init();
    instance.heads.init();
    instance.libinput_devices.init();
    instance.input_devices.init();
    instance.keyboard.init();
    instance.windows.init();
    instance.seats.init();
    instance.workspaces.init();
    instance.scratchpad.link.init();
    instance.scratchpad.windows.init();

    instance.server = if (ipc_path) |path| Server.init(path) else null;
    instance.exportCursorEnv();
}

fn exportCursorEnv(delta: *Delta) void {
    const cursor = delta.config.input.cursor;
    const theme = cursor.theme orelse {
        // Back to what delta itself was started with.
        delta.resetChildEnv("XCURSOR_THEME");
        delta.resetChildEnv("XCURSOR_SIZE");
        return;
    };

    var buf: [10]u8 = undefined;
    const size = std.fmt.bufPrint(&buf, "{d}", .{cursor.size}) catch unreachable;

    delta.child_env.put("XCURSOR_THEME", theme) catch std.process.fatal("Out of memory.", .{});
    delta.child_env.put("XCURSOR_SIZE", size) catch std.process.fatal("Out of memory.", .{});
}

fn resetChildEnv(delta: *Delta, key: [:0]const u8) void {
    if (std.c.getenv(key)) |value| {
        delta.child_env.put(key, std.mem.span(value)) catch std.process.fatal("Out of memory.", .{});
    } else _ = delta.child_env.swapRemove(key);
}

pub fn listener(
    _: *river.WindowManagerV1,
    event: river.WindowManagerV1.Event,
    _: ?*anyopaque,
) void {
    switch (event) {
        .unavailable => std.process.fatal("Another window manager is already running.", .{}),
        .finished => instance.running = false,
        .session_locked => instance.locked = true,
        .session_unlocked => instance.locked = false,
        .manage_start => instance.manageStart(),
        .render_start => instance.renderStart(),
        .window => |ev| Window.create(ev.id),
        .output => |ev| Output.create(ev.id),
        .seat => |ev| Seat.create(ev.id),
    }
}

fn manageStart(delta: *Delta) void {
    delta.manage_count += 1;
    var lap = delta.stats.lap(delta.io);
    defer lap.finish();
    {
        var it = delta.seats.iterator(.forward);
        while (it.next()) |seat| seat.noteTyping();
    }
    {
        var it = list.safeIterator(Window, .link, &delta.windows);
        while (it.next()) |window| window.maybeDestroy();
        for (delta.hand_offs.items) |h| Window.handOff(h);
        delta.hand_offs.clearRetainingCapacity();
    }
    {
        var it = list.safeIterator(Output, .link, &delta.outputs);
        while (it.next()) |output| output.maybeDestroy();
    }
    {
        var it = list.safeIterator(Seat, .link, &delta.seats);
        while (it.next()) |seat| seat.maybeDestroy();
    }
    lap.mark(.reap);
    {
        var it = list.safeIterator(Seat, .link, &delta.seats);
        while (it.next()) |seat| seat.manage();
    }
    lap.mark(.seats);
    {
        // A rule or a new window can move focus, and that raises.
        var it = list.roundIterator(Window, .link, "managed", &delta.windows, delta.manage_count);
        while (it.next()) |window| window.manage();
    }
    lap.mark(.windows);
    {
        var it = list.safeIterator(Workspace, .link, &delta.workspaces);
        while (it.next()) |workspace| {
            const output = workspace.output orelse continue;

            workspace.arrange(output);
        }
        if (delta.scratchpad.output) |output| delta.scratchpad.arrange(output);
    }
    {
        var it = list.safeIterator(Workspace, .link, &delta.workspaces);
        while (it.next()) |workspace| workspace.settle();
    }
    lap.mark(.arrange);
    if (delta.locked_applied != delta.locked) {
        delta.hide_all = delta.locked;
        delta.locked_applied = delta.locked;
        delta.publishShowDesktop();
    }
    {
        var it = list.safeIterator(Window, .link, &delta.windows);
        while (it.next()) |window| {
            window.syncSize();
            window.syncDecoration();
            window.syncVisibility();
            window.syncFadeState();
            window.syncDesktopHidden();
            window.finishMove();
        }
    }
    delta.settleScratchpad();
    {
        var it = delta.outputs.iterator(.forward);
        while (it.next()) |output| output.syncDim();
    }
    {
        var it = list.safeIterator(Seat, .link, &delta.seats);
        while (it.next()) |seat| seat.applyWarp();
    }
    {
        var it = list.safeIterator(Workspace, .link, &delta.workspaces);
        while (it.next()) |workspace| workspace.maybeDestroy();
    }

    delta.syncLayerShellDefault();
    lap.mark(.sync);
    delta.publish();
    lap.mark(.publish);
    delta.obj.manageFinish();

    if (!delta.notified) {
        delta.notified = true;
        notify.ready(delta.notify_socket);
    }
}

pub fn toggleScratchpad(delta: *Delta, seat: *Seat) void {
    if (delta.scratchpad_open) delta.closeScratchpad() else delta.openScratchpad(seat);
}

/// Slides the seat's output's windows away and the scratchpad's in.
pub fn openScratchpad(delta: *Delta, seat: *Seat) void {
    if (delta.scratchpad_open) return;
    const output = seat.output orelse delta.outputs.first() orelse return;

    const moved = delta.scratchpad.output != output;
    delta.scratchpad.output = output;
    delta.scratchpad_open = true;

    var it = delta.scratchpad.windows.iterator(.forward);
    while (it.next()) |window| {
        if (moved or window.desktop_offset.goal().eql(geom.Point.zero)) window.desktop_enter = true;
    }

    seat.dropFocus();
    _ = seat.focus(delta.scratchpad.lastFocusable());

    delta.scratchpadChanged();
}

pub fn closeScratchpad(delta: *Delta) void {
    if (!delta.scratchpad_open) return;
    delta.scratchpad_open = false;

    var it = delta.seats.iterator(.forward);
    while (it.next()) |seat| {
        const focused = seat.focused orelse {
            _ = seat.focus(null);
            continue;
        };
        if (focused.workspace != &delta.scratchpad) continue;
        seat.dropFocus();
        _ = seat.focus(null);
    }

    delta.scratchpadChanged();
}

fn scratchpadChanged(delta: *Delta) void {
    delta.dirty = true;
    delta.ipc_dirty = true;
    delta.publishShowDesktop();
}

/// Lets go of the output once a closed scratchpad's windows are off screen.
fn settleScratchpad(delta: *Delta) void {
    if (delta.scratchpad_open or delta.scratchpad.output == null) return;

    const duration = if (delta.config.animation.enabled) delta.config.animation.duration else 0;
    var it = delta.scratchpad.windows.iterator(.forward);
    while (it.next()) |window| {
        if (!window.desktop_offset.done(delta.instant(), duration)) return;
    }

    delta.scratchpad.output = null;
    delta.dirty = true;
}

pub fn publishShowDesktop(delta: *Delta) void {
    const server = if (delta.server) |*s| s else return;
    if (!server.hasStreamingClients()) return;

    const line = std.json.Stringify.valueAlloc(
        delta.gpa,
        protocol.Event{ .show_desktop = delta.hide_all or delta.scratchpad_open },
        .{},
    ) catch return;
    defer delta.gpa.free(line);
    server.publish(line);
}

pub fn activeSeat(delta: *Delta) ?*Seat {
    return delta.active_seat orelse delta.seats.first();
}

pub fn seatFor(delta: *Delta, ws: *Workspace) ?*Seat {
    const active = delta.activeSeat();
    if (active) |seat| {
        if (seat.workspace() == ws) return seat;
    }

    var it = delta.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (seat.workspace() == ws) return seat;
    }

    return active;
}

fn syncLayerShellDefault(delta: *Delta) void {
    const seat = delta.activeSeat() orelse return;
    const output = seat.output orelse return;
    if (delta.default_output == output) return;

    const shell = output.shell orelse return;
    shell.setDefault();
    delta.default_output = output;
}

fn renderStart(delta: *Delta) void {
    delta.render_count += 1;
    const start = Stats.now(delta.io);
    delta.stats.frame(start, delta.animating_since != null);
    defer delta.stats.render.record(Stats.now(delta.io) -| start);

    var outputs = delta.outputs.iterator(.forward);
    while (outputs.next()) |output| output.drawDim();

    var it = delta.windows.iterator(.forward);
    while (it.next()) |window| {
        window.syncPosition();
        window.syncFade();
        window.syncDropPreview();
        window.syncNotice();
    }

    delta.obj.renderFinish();
}

pub fn reload(delta: *Delta) void {
    const path = delta.config_path orelse {
        log.warn("no config path, nothing to reload", .{});
        return;
    };

    const start = Stats.now(delta.io);
    defer delta.stats.reload.record(Stats.now(delta.io) -| start);

    var report: ?[]const u8 = null;
    defer if (report) |r| delta.gpa.free(r);

    const parsed = Config.load(delta.gpa, delta.io, path, &report) catch {
        log.err("out of memory reloading {s}", .{path});
        return;
    };

    if (parsed) |next| {
        const input = delta.config.input;
        const new = next.config.input;
        const cursor_changed = !input.cursor.sameTheme(new.cursor);
        const touchpad_changed = !std.meta.eql(input.touchpad, new.touchpad);
        const pointer_changed = !std.meta.eql(input.pointer, new.pointer);

        var old = delta.config_arena;
        delta.config = next.config;
        delta.config_arena = next.arena;
        old.deinit();

        var it = list.safeIterator(Seat, .link, &delta.seats);
        while (it.next()) |seat| {
            seat.reloadBindings();
            if (cursor_changed) seat.applyCursorTheme();
        }
        delta.exportCursorEnv();
        Libinput.applyAll(touchpad_changed, pointer_changed);
        Keyboard.applyAll();

        delta.dirty = true;

        log.info("reloaded {s}", .{path});
        return;
    }

    const message = report orelse return;
    log.err("{s}: {s}", .{ path, message });
    log.err("keeping the running configuration", .{});

    delta.reportConfigError(message);
}

pub fn scheduleReload(delta: *Delta) void {
    delta.reload_deadline = delta.millis() + reload_debounce_ms;
}

pub fn deinit(delta: *Delta) void {
    delta.shutting_down = true;
    delta.clipboard_read.close();

    while (delta.seats.first()) |seat| {
        seat.removed = true;
        seat.maybeDestroy();
    }
    while (delta.windows.first()) |window| {
        window.closed = true;
        window.maybeDestroy();
    }
    delta.hand_offs.deinit(delta.gpa);
    while (delta.outputs.first()) |output| {
        output.removed = true;
        output.maybeDestroy();
    }
    while (delta.workspaces.first()) |ws| ws.destroy();
    while (delta.heads.first()) |head| head.destroy();
    delta.keyboard.deinit();
    while (delta.libinput_devices.first()) |device| device.destroy();
    while (delta.input_devices.first()) |device| device.destroy();

    delta.config_arena.deinit();
    delta.child_env.deinit();
    if (delta.server) |*server| server.deinit();

    delta.ipc_arena.deinit();
    delta.ipc_buf.deinit(delta.gpa);
    delta.ipc_reply.deinit(delta.gpa);
}

fn publish(delta: *Delta) void {
    if (!delta.ipc_dirty) return;
    delta.ipc_dirty = false;

    const server = if (delta.server) |*s| s else return;
    if (!server.hasStreamingClients()) return;

    _ = delta.ipc_arena.reset(.retain_capacity);
    const arena = delta.ipc_arena.allocator();
    delta.ipc_buf.clearRetainingCapacity();
    delta.stats.ipc_publishes += 1;

    // Only the kinds that changed are sent (see Publisher), in this order.
    const sent = delta.publishKinds(arena) catch {
        // Some hashes may already be updated for lines never sent.
        delta.publisher.reset();
        return;
    };
    if (sent == 0) return;

    delta.stats.ipc_events += sent;
    server.publishRaw(delta.ipc_buf.items);
}

fn publishKinds(delta: *Delta, arena: std.mem.Allocator) !u64 {
    const p = &delta.publisher;
    const out = &delta.ipc_buf;
    var sent: u64 = 0;
    sent += @intFromBool(try p.add(delta.gpa, out, .outputs, try snapshot.outputs(arena)));
    sent += @intFromBool(try p.add(delta.gpa, out, .workspaces, try snapshot.workspaces(arena)));
    sent += @intFromBool(try p.add(delta.gpa, out, .windows, try snapshot.windows(arena)));
    return sent;
}

fn reportConfigError(delta: *Delta, message: []const u8) void {
    const command = delta.config.on_error orelse return;
    if (command.len == 0) return;

    const argv = delta.gpa.alloc([]const u8, command.len + 1) catch return;
    defer delta.gpa.free(argv);

    @memcpy(argv[0..command.len], command);
    argv[command.len] = message;

    spawnWith(argv, .{ .origin = false });
}

pub fn requestStop(delta: *Delta) void {
    if (delta.stop_deadline != null) return;

    std.log.info("shutting down", .{});
    delta.obj.stop();
    delta.stop_deadline = delta.millis() + stop_timeout_ms;
}

pub fn stopping(delta: *const Delta) bool {
    return delta.stop_deadline != null;
}

/// The fastest output refresh in mHz, 0 if none is known.
pub fn fastestRefresh(delta: *Delta) i32 {
    var fastest: i32 = 0;

    var it = delta.outputs.iterator(.forward);
    while (it.next()) |output| {
        const mode = output.mode orelse continue;
        if (mode.refresh > fastest) fastest = mode.refresh;
    }

    return fastest;
}

fn frameInterval(delta: *Delta) i64 {
    const fastest = delta.fastestRefresh();
    if (fastest <= 0) return @divTrunc(std.time.ns_per_s, 60);

    return @max(std.time.ns_per_ms, @divTrunc(1_000 * std.time.ns_per_s, @as(i64, fastest)));
}

const Cause = union(enum) {
    none,
    motion: *Window,
    fade: *Window,
    workspace: *Workspace,
    dim: *Output,
    scratchpad,
};

fn animationCause(delta: *Delta) Cause {
    if (!delta.config.animation.enabled) return .none;

    var win_it = delta.windows.iterator(.forward);
    while (win_it.next()) |window| {
        if (window.animating()) return .{ .motion = window };
        if (window.fading()) return .{ .fade = window };
    }
    var ws_it = delta.workspaces.iterator(.forward);
    while (ws_it.next()) |ws| {
        if (ws.animating()) return .{ .workspace = ws };
    }
    var out_it = delta.outputs.iterator(.forward);
    while (out_it.next()) |output| {
        if (output.dimming()) return .{ .dim = output };
    }
    if (!delta.scratchpad_open and delta.scratchpad.output != null) return .scratchpad;
    return .none;
}

fn animating(delta: *Delta) bool {
    return delta.animationCause() != .none;
}

fn reportStuckAnimation(delta: *Delta, cause: Cause, now: i64) void {
    const newest: ?Instant = switch (cause) {
        .motion, .fade => |w| w.newestAnimationStart(),
        .workspace => |ws| ws.offset.startedAt(),
        .dim => |output| output.dim.startedAt(),
        .none, .scratchpad => null,
    };
    if (newest) |start| {
        if (delta.instant().since(start) < stuck_animation_ms * std.time.us_per_ms) {
            delta.animating_since = now;
            return;
        }
    }

    const since = delta.animating_since orelse {
        delta.animating_since = now;
        return;
    };
    if (now - since < stuck_animation_ms) return;
    if (now - delta.last_anim_report < stuck_animation_ms) return;
    delta.last_anim_report = now;

    const secs = @divTrunc(now - since, 1000);
    switch (cause) {
        .none => {},
        .motion => |w| log.warn("animation active for {d}s, held by window {s} (motion/desktop_offset/border_focus/drop_alpha/notice/flash)", .{ secs, w.identifier() }),
        .fade => |w| log.warn("animation active for {d}s, held by window {s} (fade, pending_fade={})", .{ secs, w.identifier(), w.pending_fade }),
        .workspace => |ws| log.warn("animation active for {d}s, held by workspace {d} (slide offset)", .{ secs, ws.id }),
        .dim => |output| log.warn("animation active for {d}s, held by output {s} (scratchpad dim)", .{ secs, output.name orelse "?" }),
        .scratchpad => log.warn("animation active for {d}s, held by the closing scratchpad", .{secs}),
    }
}

/// How long the loop may sleep, in ns. null = until something happens.
pub fn pollTimeout(delta: *Delta) ?u64 {
    var soonest: ?i64 = null;
    const ms = std.time.ns_per_ms;

    var it = delta.seats.iterator(.forward);
    while (it.next()) |seat| {
        const deadline = seat.repeatDeadline() orelse continue;
        soonest = earliest(soonest, deadline * ms);
    }

    if (delta.stop_deadline) |deadline| soonest = earliest(soonest, deadline * ms);
    if (delta.reload_deadline) |deadline| soonest = earliest(soonest, deadline * ms);

    if (delta.clipboard_read.deadline()) |deadline| soonest = earliest(soonest, deadline * ms);

    var windows = delta.windows.iterator(.forward);
    while (windows.next()) |window| {
        const deadline = window.noticeDeadline() orelse continue;
        soonest = earliest(soonest, deadline * ms);
    }

    if (delta.server) |*server| {
        if (server.deadline(delta.now)) |deadline| soonest = earliest(soonest, deadline * ms);
    }

    if (delta.animating()) {
        soonest = earliest(soonest, @max(delta.next_frame_ns orelse delta.now_ns, delta.now_ns));
    }

    const at = soonest orelse return null;

    return @intCast(@max(0, at - delta.sampleNanos()));
}

fn earliest(a: ?i64, b: i64) i64 {
    return if (a) |x| @min(x, b) else b;
}

pub fn tick(delta: *Delta) void {
    const now = delta.millis();

    if (delta.stop_deadline) |deadline| {
        if (now >= deadline) {
            std.log.warn("no finished event within {d}ms, exiting anyway", .{stop_timeout_ms});
            delta.running = false;
            return;
        }
    }

    if (delta.reload_deadline) |deadline| {
        if (now >= deadline) {
            delta.reload_deadline = null;
            delta.reload();
        }
    }

    var it = list.safeIterator(Seat, .link, &delta.seats);
    while (it.next()) |seat| seat.tick(now);

    var windows = delta.windows.iterator(.forward);
    while (windows.next()) |window| window.expireNotice(now);
    delta.clipboard_read.tick(now);

    const cause = delta.animationCause();
    if (cause != .none) {
        delta.reportStuckAnimation(cause, delta.now);
        const due = delta.next_frame_ns orelse delta.now_ns;
        if (delta.now_ns >= due) {
            delta.next_frame_ns = nextFrame(due, delta.now_ns, delta.frameInterval());
            delta.dirty = true;
            delta.stats.animation_frames += 1;
        }
    } else {
        if (delta.animating_since != null) delta.dirty = true;
        delta.next_frame_ns = null;
        delta.animating_since = null;
    }
}

fn nextFrame(due: i64, now: i64, interval: i64) i64 {
    const next = due + interval;
    return if (next > now) next else now + interval;
}

fn sampleNanos(delta: *const Delta) i64 {
    return @intCast(std.Io.Clock.now(.awake, delta.io).toNanoseconds());
}

pub fn tickClock(delta: *Delta) void {
    delta.now_ns = delta.sampleNanos();
    delta.now = @divTrunc(delta.now_ns, std.time.ns_per_ms);
}

pub fn millis(delta: *const Delta) i64 {
    return delta.now;
}

pub fn instant(delta: *const Delta) Instant {
    return .fromMicros(@divTrunc(delta.now_ns, std.time.ns_per_us));
}

test "frames stay on the refresh schedule despite wakeup latency" {
    const interval: i64 = 6_944_444; // 144 Hz
    const start: i64 = 1_000_000_000;
    var due = start;
    for (0..144) |_| due = nextFrame(due, due + 300_000, interval);
    try std.testing.expectEqual(start + 144 * interval, due);
}

test "a stalled frame restarts the schedule instead of bursting" {
    const interval: i64 = 6_944_444;
    try std.testing.expectEqual(@as(i64, 50_000_000 + interval), nextFrame(0, 50_000_000, interval));
}

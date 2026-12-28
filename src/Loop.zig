const std = @import("std");
const wayland = @import("wayland");

const posix = std.posix;
const wl = wayland.client.wl;

const wm = &@import("Delta.zig").instance;
const handler = @import("ipc/handler.zig");

const Watcher = @import("Watcher.zig");
const Server = @import("ipc/Server.zig");
const Stats = @import("util/stats.zig");

const Loop = @This();

const log = std.log.scoped(.default);

display: *wl.Display,
signals: posix.fd_t,
watcher: ?Watcher,
fds: [5 + Server.max_clients]posix.pollfd,
last_manage: u64 = 0,
last_render: u64 = 0,
last_report: i64 = 0,
wakeups: u64 = 0,
timeouts: u64 = 0,

const wayland_fd = 0;
const signal_fd = 1;
const watch_fd = 2;
const clipboard_fd = 3;
const ipc_fds = 4;

pub fn init(display: *wl.Display) !Loop {
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, posix.SIG.INT);
    posix.sigaddset(&mask, posix.SIG.TERM);
    posix.sigaddset(&mask, posix.SIG.HUP);
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);

    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.PIPE, &ignore, null);

    const no_zombies: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.NOCLDWAIT,
    };
    posix.sigaction(posix.SIG.CHLD, &no_zombies, null);

    const flags: u32 = @bitCast(posix.O{ .CLOEXEC = true, .NONBLOCK = true });
    const signals = try posix.signalfd(-1, &mask, flags);

    const watcher = if (wm.config_path) |path| Watcher.init(path) else null;
    if (watcher != null) {
        log.info("watching {s} for changes", .{wm.config_path.?});
    }

    var loop: Loop = .{
        .display = display,
        .signals = signals,
        .watcher = watcher,
        .fds = @splat(.{ .fd = -1, .events = posix.POLL.IN, .revents = 0 }),
    };

    loop.fds[wayland_fd].fd = display.getFd();
    loop.fds[signal_fd].fd = signals;
    loop.fds[watch_fd].fd = if (watcher) |w| w.fd else -1;

    return loop;
}

pub fn deinit(loop: *Loop) void {
    if (loop.watcher) |*w| w.deinit();
    _ = std.c.close(loop.signals);
}

pub fn run(loop: *Loop) !void {
    while (wm.running) {
        while (!loop.display.prepareRead()) {
            if (loop.display.dispatchPending() != .SUCCESS) return lost();
        }
        // What was just dispatched may have asked for one, and poll() can sleep.
        requestManage();

        loop.fds[wayland_fd].events = posix.POLL.IN;
        switch (loop.display.flush()) {
            .SUCCESS => {},
            // River isn't reading. The rest stays queued until it does.
            .AGAIN => loop.fds[wayland_fd].events |= posix.POLL.OUT,
            else => {
                // libwayland logs why, if River said so before it hung up.
                _ = loop.display.readEvents();
                _ = loop.display.dispatchPending();
                return lost();
            },
        }
        loop.fds[watch_fd].fd = if (loop.watcher) |w| w.fd else -1; // -1 once it gave up
        loop.fds[clipboard_fd].fd = wm.clipboard_read.fd;
        if (wm.server) |*server| server.fill(loop.fds[ipc_fds..], wm.millis());

        const ready = wait(&loop.fds, wm.pollTimeout()) catch |err| {
            loop.display.cancelRead();
            return err;
        };

        const woke = Stats.now(wm.io);
        defer wm.stats.wake.record(Stats.now(wm.io) -| woke);

        loop.wakeups += 1;
        wm.stats.wakeups += 1;
        if (ready == 0) {
            loop.timeouts += 1;
            wm.stats.timer_wakeups += 1;
        }

        wm.tickClock();

        const report_now = wm.millis();
        if (report_now - loop.last_report >= 1000) {
            log.debug("{d} wakeups/s ({d} timer), {d} manage/s, {d} render/s", .{
                loop.wakeups,
                loop.timeouts,
                wm.manage_count - loop.last_manage,
                wm.render_count - loop.last_render,
            });

            loop.wakeups = 0;
            loop.timeouts = 0;
            loop.last_manage = wm.manage_count;
            loop.last_render = wm.render_count;
            loop.last_report = report_now;
        }

        // Also after a hang-up, whose reason comes first.
        if (loop.fds[wayland_fd].revents & ~@as(i16, posix.POLL.OUT) != 0) {
            if (loop.display.readEvents() != .SUCCESS) return lost();
        } else {
            loop.display.cancelRead();
        }

        if (loop.display.dispatchPending() != .SUCCESS) return lost();
        if (loop.fds[signal_fd].revents & posix.POLL.IN != 0) loop.readSignals();
        if (loop.fds[watch_fd].revents & posix.POLL.IN != 0) {
            if (loop.watcher) |*w| {
                if (w.drain()) wm.scheduleReload();
            }
        }

        if (loop.fds[clipboard_fd].revents != 0) wm.clipboard_read.readable();

        if (wm.server) |*server| server.dispatch(loop.fds[ipc_fds..], handler.handle, wm.millis());
        wm.tick();
        requestManage();
    }
}

fn requestManage() void {
    if (!wm.dirty) return;
    wm.dirty = false;
    wm.obj.manageDirty();
    wm.stats.manage_dirty += 1;
}

fn wait(fds: []posix.pollfd, timeout_ns: ?u64) posix.PPollError!usize {
    var ts: posix.timespec = undefined;
    const ts_ptr: ?*const posix.timespec = if (timeout_ns) |ns| ptr: {
        ts = .{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
        break :ptr &ts;
    } else null;

    while (true) {
        return posix.ppoll(fds, ts_ptr, null) catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => |e| return e,
        };
    }
}

fn lost() error{ConnectionLost}!void {
    if (wm.stopping()) {
        wm.running = false;
        return;
    }

    log.err("lost the Wayland connection", .{});
    return error.ConnectionLost;
}

fn readSignals(loop: *Loop) void {
    var info: std.os.linux.signalfd_siginfo = undefined;
    const bytes = std.mem.asBytes(&info);

    while (true) {
        const n = posix.read(loop.signals, bytes) catch |err| switch (err) {
            error.WouldBlock => return,
            else => {
                log.err("failed to read signal: {s}", .{@errorName(err)});
                return;
            },
        };
        if (n != bytes.len) return;

        const sig: posix.SIG = @fromBackingInt(@intCast(info.signo));
        switch (sig) {
            .INT, .TERM => wm.requestStop(),
            .HUP => wm.reload(),
            else => {},
        }
    }
}

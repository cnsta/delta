const std = @import("std");

const wm = &@import("../Delta.zig").instance;
const protocol = @import("protocol.zig");
const snapshot = @import("snapshot.zig");

const cli = @import("../cli.zig");
const Notice = @import("../Notice.zig");
const spawn = @import("../spawn.zig").spawn;
const Stats = @import("../util/stats.zig");

const log = std.log.scoped(.ipc);

pub fn handle(request: []const u8, streaming: *bool, may_stream: bool) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(wm.gpa);
    defer arena.deinit();

    const line = reply(arena.allocator(), request, streaming, may_stream) catch |err| {
        log.warn("failed to answer an IPC request: {t}", .{err});
        return "{\"err\":\"internal error\"}";
    };

    wm.ipc_reply.clearRetainingCapacity();
    wm.ipc_reply.appendSlice(wm.gpa, line) catch {
        return "{\"err\":\"internal error\"}";
    };
    return wm.ipc_reply.items;
}

fn reply(arena: std.mem.Allocator, request: []const u8, streaming: *bool, may_stream: bool) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(
        protocol.Request,
        arena,
        request,
        .{ .ignore_unknown_fields = true },
    ) catch {
        return try stringify(arena, protocol.Reply{ .err = "malformed request" });
    };

    switch (parsed) {
        .version => return try stringify(arena, protocol.Reply{ .version = cli.version }),

        .windows => {
            const windows = try snapshot.windowInfos(arena);
            return try stringify(arena, protocol.Reply{ .windows = windows });
        },

        .workspaces => {
            const workspaces = try snapshot.workspaces(arena);
            return try stringify(arena, protocol.Reply{ .workspaces = workspaces });
        },

        .outputs => {
            const outputs = try snapshot.outputInfos(arena);
            return try stringify(arena, protocol.Reply{ .outputs = outputs });
        },

        .layers => {
            const layers = try snapshot.layers(arena);
            return try stringify(arena, protocol.Reply{ .layers = layers });
        },

        .focused_window => {
            var found: ?protocol.WindowInfo = null;
            for (try snapshot.windowInfos(arena)) |window| {
                if (window.focused) found = window;
            }

            return try stringify(arena, protocol.Reply{ .focused_window = found });
        },

        .action => |action| {
            if (action.invalid()) |reason| {
                return try stringify(arena, protocol.Reply{ .err = reason });
            }
            const queued = if (wm.activeSeat()) |seat| !seat.pending.isEmpty() else false;
            if (action == .spawn and !queued) {
                if (!wm.hide_all) spawn(action.spawn);
                return try stringify(arena, protocol.Reply{ .ok = {} });
            }

            const seat = wm.activeSeat() orelse {
                return try stringify(arena, protocol.Reply{ .err = "no seat" });
            };

            const owned = action.dupe(seat.ipc_args.allocator()) catch {
                return try stringify(arena, protocol.Reply{ .err = "out of memory" });
            };
            if (!seat.pending.push(owned)) {
                return try stringify(arena, protocol.Reply{ .err = "action queue is full" });
            }
            wm.dirty = true;

            return try stringify(arena, protocol.Reply{ .ok = {} });
        },

        .event_stream => {
            if (!may_stream) return try stringify(arena, protocol.Reply{ .err = "too many event streams" });
            streaming.* = true;

            wm.publisher.reset();
            wm.ipc_dirty = true;
            wm.dirty = true;

            return try stringify(arena, protocol.Reply{ .ok = {} });
        },

        .notice => |notice| {
            const reason: ?[]const u8 = reason: {
                const text: Notice.Text = .from(notice.text);
                if (text.len == 0) break :reason "a notice needs text";
                if (!wm.config.notice.enabled) break :reason "notices are disabled in the config";
                if (wm.locked) break :reason "the session is locked";
                const seat = wm.activeSeat() orelse break :reason "no seat";
                const window = seat.focused orelse break :reason "no window is focused";
                if (!window.showNotice(text)) break :reason "the focused window cannot show a notice";
                break :reason null;
            };
            return try stringify(arena, if (reason) |r| protocol.Reply{ .err = r } else protocol.Reply{ .ok = {} });
        },

        .stats => |options| {
            const now = Stats.now(wm.io);
            var stats = try wm.stats.report(arena, now);
            stats.windows = @intCast(wm.windows.length());
            stats.outputs = @intCast(wm.outputs.length());
            stats.refresh = wm.fastestRefresh();

            if (options.reset) wm.stats.reset(now);

            return try stringify(arena, protocol.Reply{ .stats = stats });
        },
    }
}

fn stringify(arena: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

test "an event stream is refused when every stream slot is taken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var streaming = false;
    const line = try reply(arena.allocator(), "{\"event_stream\":{}}", &streaming, false);
    try std.testing.expectEqualStrings("{\"err\":\"too many event streams\"}", line);
    try std.testing.expect(!streaming);
}

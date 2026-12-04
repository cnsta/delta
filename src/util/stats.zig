const std = @import("std");

const protocol = @import("../ipc/protocol.zig");

const Stats = @This();

pub const ring_len = 4096;

pub const Phase = enum { reap, seats, windows, arrange, sync, publish };

reset_at: u64 = 0,

manage: Ring = .{},
render: Ring = .{},
wake: Ring = .{},
frame_interval: Ring = .{},
reload: Ring = .{},

phases: std.EnumArray(Phase, u64) = .initFill(0),

wakeups: u64 = 0,
timer_wakeups: u64 = 0,
manage_dirty: u64 = 0,
animation_frames: u64 = 0,
ipc_publishes: u64 = 0,
ipc_events: u64 = 0,

last_frame: ?u64 = null,

allocs_at_reset: u64 = 0,
bytes_at_reset: u64 = 0,

pub fn reset(stats: *Stats, at: u64) void {
    stats.* = .{
        .reset_at = at,
        .allocs_at_reset = counting.allocs,
        .bytes_at_reset = counting.bytes,
    };
}

pub fn lap(stats: *Stats, io: std.Io) Lap {
    const t = now(io);
    return .{ .stats = stats, .io = io, .start = t, .last = t };
}

pub const Lap = struct {
    stats: *Stats,
    io: std.Io,
    start: u64,
    last: u64,

    pub fn mark(l: *Lap, phase: Phase) void {
        const t = now(l.io);
        l.stats.phases.getPtr(phase).* += t -| l.last;
        l.last = t;
    }

    pub fn finish(l: *Lap) void {
        l.stats.manage.record(l.last -| l.start);
    }
};

pub fn frame(stats: *Stats, t: u64, animating: bool) void {
    if (!animating) {
        stats.last_frame = null;
        return;
    }
    if (stats.last_frame) |last| stats.frame_interval.record(t -| last);
    stats.last_frame = t;
}

pub fn report(stats: *const Stats, scratch: std.mem.Allocator, t: u64) !protocol.Stats {
    const manages = stats.manage.count;
    var phases: protocol.Stats.Phases = .{};
    if (manages > 0) {
        inline for (@typeInfo(Phase).@"enum".field_names) |name| {
            const sum = stats.phases.get(@field(Phase, name));
            @field(phases, name ++ "_us") = micros(sum) / @as(f64, @floatFromInt(manages));
        }
    }

    return .{
        .elapsed_ms = @intCast((t -| stats.reset_at) / std.time.ns_per_ms),
        .wakeups = stats.wakeups,
        .timer_wakeups = stats.timer_wakeups,
        .manage_dirty = stats.manage_dirty,
        .animation_frames = stats.animation_frames,
        .ipc_publishes = stats.ipc_publishes,
        .ipc_events = stats.ipc_events,
        .allocs = counting.allocs -| stats.allocs_at_reset,
        .alloc_bytes = counting.bytes -| stats.bytes_at_reset,
        .live_bytes = counting.live,
        .manage = try stats.manage.summary(scratch),
        .render = try stats.render.summary(scratch),
        .wake = try stats.wake.summary(scratch),
        .frame_interval = try stats.frame_interval.summary(scratch),
        .reload = try stats.reload.summary(scratch),
        .phases = phases,
    };
}

pub fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.now(.awake, io).toNanoseconds());
}

fn micros(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_us;
}

pub const Ring = struct {
    samples: [ring_len]u32 = undefined,
    next: usize = 0,
    filled: usize = 0,

    count: u64 = 0,
    sum: u64 = 0,
    max: u32 = 0,

    pub fn record(ring: *Ring, ns: u64) void {
        const v: u32 = @intCast(@min(ns, std.math.maxInt(u32)));
        ring.samples[ring.next] = v;
        ring.next = (ring.next + 1) % ring_len;
        ring.filled = @min(ring.filled + 1, ring_len);

        ring.count += 1;
        ring.sum += v;
        ring.max = @max(ring.max, v);
    }

    pub fn summary(ring: *const Ring, scratch: std.mem.Allocator) !protocol.Timing {
        if (ring.count == 0) return .{};

        const sorted = try scratch.dupe(u32, ring.samples[0..ring.filled]);
        defer scratch.free(sorted);
        std.mem.sortUnstable(u32, sorted, {}, std.sort.asc(u32));

        return .{
            .count = ring.count,
            .mean_us = micros(ring.sum) / @as(f64, @floatFromInt(ring.count)),
            .p50_us = micros(rank(sorted, 50)),
            .p90_us = micros(rank(sorted, 90)),
            .p99_us = micros(rank(sorted, 99)),
            .max_us = micros(ring.max),
        };
    }

    fn rank(sorted: []const u32, percent: u64) u64 {
        const index = (sorted.len * percent + 99) / 100;
        return sorted[@max(index, 1) - 1];
    }
};

pub var counting: Counting = .{ .child = std.heap.page_allocator };

pub const Counting = struct {
    child: std.mem.Allocator,

    allocs: u64 = 0,
    bytes: u64 = 0,
    live: i64 = 0,

    pub fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = c.child.rawAlloc(len, alignment, ret) orelse return null;
        _ = @atomicRmw(u64, &c.allocs, .Add, 1, .monotonic);
        c.grew(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(memory, alignment, new_len, ret)) return false;
        c.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = c.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        c.grew(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.child.rawFree(memory, alignment, ret);
        _ = @atomicRmw(i64, &c.live, .Sub, @intCast(memory.len), .monotonic);
    }

    fn grew(c: *Counting, old_len: usize, new_len: usize) void {
        const delta = @as(i64, @intCast(new_len)) - @as(i64, @intCast(old_len));
        _ = @atomicRmw(i64, &c.live, .Add, delta, .monotonic);
        if (delta > 0) _ = @atomicRmw(u64, &c.bytes, .Add, @intCast(delta), .monotonic);
    }
};

test "ring percentiles use nearest rank over retained samples" {
    var ring: Ring = .{};
    for (1..101) |i| ring.record(i * 1000);

    const t = try ring.summary(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 100), t.count);
    try std.testing.expectEqual(@as(f64, 50), t.p50_us);
    try std.testing.expectEqual(@as(f64, 90), t.p90_us);
    try std.testing.expectEqual(@as(f64, 99), t.p99_us);
    try std.testing.expectEqual(@as(f64, 100), t.max_us);
    try std.testing.expectEqual(@as(f64, 50.5), t.mean_us);
}

test "a full ring keeps only the newest samples for percentiles" {
    var ring: Ring = .{};
    for (0..ring_len) |_| ring.record(1_000_000);
    for (0..ring_len) |_| ring.record(1000);

    const t = try ring.summary(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 2 * ring_len), t.count);
    try std.testing.expectEqual(@as(f64, 1), t.p99_us);
    try std.testing.expectEqual(@as(f64, 1000), t.max_us);
}

test "an empty ring reports zeros" {
    const ring: Ring = .{};
    const t = try ring.summary(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), t.count);
    try std.testing.expectEqual(@as(f64, 0), t.p99_us);
}

test "frame intervals skip gaps outside animations" {
    var stats: Stats = .{};
    stats.frame(1000, true);
    stats.frame(2000, true);
    stats.frame(9000, false);
    stats.frame(50_000, true);
    stats.frame(51_500, true);
    try std.testing.expectEqual(@as(u64, 2), stats.frame_interval.count);
    try std.testing.expectEqual(@as(u32, 1500), stats.frame_interval.max);
}

test "the counting allocator tracks allocs and live bytes" {
    var c: Counting = .{ .child = std.testing.allocator };
    const a = c.allocator();

    const buf = try a.alloc(u8, 100);
    try std.testing.expectEqual(@as(u64, 1), c.allocs);
    try std.testing.expectEqual(@as(i64, 100), c.live);

    a.free(buf);
    try std.testing.expectEqual(@as(i64, 0), c.live);
    try std.testing.expectEqual(@as(u64, 100), c.bytes);
}

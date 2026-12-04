const std = @import("std");

const geom = @import("geom.zig");

pub const Instant = enum(i64) {
    _,

    pub fn fromMillis(ms: i64) Instant {
        return @fromBackingInt(@intCast(ms * std.time.us_per_ms));
    }

    pub fn fromMicros(us: i64) Instant {
        return @fromBackingInt(@intCast(us));
    }

    pub fn since(now: Instant, start: Instant) i64 {
        return @backingInt(now) - @backingInt(start);
    }
};

fn progress(elapsed: i64, duration: i64) ?f32 {
    const span = duration * std.time.us_per_ms;
    if (elapsed >= span) return null;
    if (elapsed <= 0) return 0;
    return @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(span));
}

pub const Curve = enum {
    linear,

    ease_out,

    ease_in_out,

    overshoot,

    pub fn apply(curve: Curve, t: f32) f32 {
        return switch (curve) {
            .linear => t,

            .ease_out => out: {
                const inv = 1.0 - t;
                break :out @mulAdd(f32, inv * inv, -inv, 1.0);
            },

            .ease_in_out => if (t < 0.5)
                4 * t * t * t
            else inout: {
                const c = @mulAdd(f32, -2.0, t, 2.0);
                break :inout @mulAdd(f32, -c / 2.0, c * c, 1.0);
            },

            .overshoot => back: {
                const back: f32 = 1.70158;
                const inv = t - 1.0;
                const inv2 = inv * inv;
                const inv3 = inv2 * inv;
                break :back @mulAdd(f32, back, inv3, @mulAdd(f32, back, inv2, inv3 + 1.0));
            },
        };
    }
};

pub const Fade = union(enum) {
    settled: f32,

    moving: struct {
        from: f32,
        to: f32,
        start: Instant,
    },

    pub fn retarget(fade: *Fade, target: f32, now: Instant, duration: i64, curve: Curve) void {
        if (fade.goal() == target) return;

        if (duration <= 0) {
            fade.* = .{ .settled = target };
            return;
        }

        const cur_val = fade.at(now, duration, curve);
        fade.* = .{ .moving = .{ .from = cur_val, .to = target, .start = now } };
    }

    pub fn at(fade: Fade, now: Instant, duration: i64, curve: Curve) f32 {
        switch (fade) {
            .settled => |v| return v,
            .moving => |m| {
                const t = progress(now.since(m.start), duration) orelse return m.to;
                const eased = curve.apply(t);

                return m.from + (m.to - m.from) * eased;
            },
        }
    }

    pub fn done(fade: Fade, now: Instant, duration: i64) bool {
        return switch (fade) {
            .settled => true,
            .moving => |m| progress(now.since(m.start), duration) == null,
        };
    }

    pub fn goal(fade: Fade) f32 {
        return switch (fade) {
            .settled => |v| v,
            .moving => |m| m.to,
        };
    }

    pub fn startedAt(fade: Fade) ?Instant {
        return switch (fade) {
            .settled => null,
            .moving => |m| m.start,
        };
    }
};

pub const Lerp = union(enum) {
    settled: geom.Point,

    moving: struct {
        from: geom.Point,
        to: geom.Point,

        start: Instant,
    },

    pub const zero: Lerp = .{ .settled = geom.Point.zero };

    pub fn retarget(
        lerp: *Lerp,
        target: geom.Point,
        now: Instant,
        duration: i64,
        curve: Curve,
    ) void {
        if (lerp.goal().eql(target)) return;

        if (duration <= 0) {
            lerp.* = .{ .settled = target };
            return;
        }

        const current = lerp.at(now, duration, curve);

        if (lerp.* == .settled and current.eql(target)) {
            lerp.* = .{ .settled = target };
            return;
        }

        lerp.* = .{ .moving = .{ .from = current, .to = target, .start = now } };
    }

    pub fn at(lerp: Lerp, now: Instant, duration: i64, curve: Curve) geom.Point {
        switch (lerp) {
            .settled => |p| return p,
            .moving => |m| {
                const t = progress(now.since(m.start), duration) orelse return m.to;
                const eased = curve.apply(t);

                return .{
                    .x = m.from.x + scale(m.to.x - m.from.x, eased),
                    .y = m.from.y + scale(m.to.y - m.from.y, eased),
                };
            },
        }
    }

    pub fn done(lerp: Lerp, now: Instant, duration: i64) bool {
        return switch (lerp) {
            .settled => true,
            .moving => |m| progress(now.since(m.start), duration) == null,
        };
    }

    pub fn settle(lerp: *Lerp) void {
        switch (lerp.*) {
            .settled => {},
            .moving => |m| lerp.* = .{ .settled = m.to },
        }
    }

    pub fn goal(lerp: Lerp) geom.Point {
        return switch (lerp) {
            .settled => |p| p,
            .moving => |m| m.to,
        };
    }

    pub fn startedAt(lerp: Lerp) ?Instant {
        return switch (lerp) {
            .settled => null,
            .moving => |m| m.start,
        };
    }
};

fn scale(extent: i32, factor: f32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(extent)) * factor));
}

const at_ms = Instant.fromMillis;

test "an animation begins at from and ends at to" {
    var lerp: Lerp = .zero;
    lerp.retarget(.{ .x = 100, .y = 200 }, at_ms(1000), 150, .ease_out);

    try std.testing.expectEqual(geom.Point{ .x = 0, .y = 0 }, lerp.at(at_ms(1000), 150, .ease_out));
    try std.testing.expectEqual(geom.Point{ .x = 100, .y = 200 }, lerp.at(at_ms(1150), 150, .ease_out));

    try std.testing.expectEqual(geom.Point{ .x = 100, .y = 200 }, lerp.at(at_ms(9999), 150, .ease_out));
}

test "retargeting mid-flight starts from where the window is" {
    var lerp: Lerp = .zero;
    lerp.retarget(.{ .x = 100, .y = 0 }, at_ms(0), 100, .linear);

    const halfway = lerp.at(at_ms(50), 100, .linear);
    try std.testing.expectEqual(@as(i32, 50), halfway.x);

    lerp.retarget(.{ .x = 200, .y = 0 }, at_ms(50), 100, .linear);
    try std.testing.expectEqual(halfway, lerp.at(at_ms(50), 100, .linear));
}

test "a zero duration settles immediately" {
    var lerp: Lerp = .zero;
    lerp.retarget(.{ .x = 100, .y = 100 }, at_ms(0), 0, .ease_out);

    try std.testing.expect(lerp.done(at_ms(0), 0));
    try std.testing.expectEqual(geom.Point{ .x = 100, .y = 100 }, lerp.at(at_ms(0), 0, .ease_out));
}

test "curves start at zero and end at one" {
    for (std.enums.values(Curve)) |curve| {
        try std.testing.expectApproxEqAbs(@as(f32, 0), curve.apply(0), 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 1), curve.apply(1), 0.001);
    }
}

test "overshoot actually overshoots and comes back" {
    var above = false;
    var t: f32 = 0;
    while (t <= 1.0) : (t += 0.01) {
        if (Curve.overshoot.apply(t) > 1.0) above = true;
    }

    try std.testing.expect(above);
    try std.testing.expectApproxEqAbs(@as(f32, 1), Curve.overshoot.apply(1), 0.001);
}

test "a fade reaches its target and stops" {
    var fade: Fade = .{ .settled = 1 };
    fade.retarget(0, at_ms(0), 100, .linear);

    try std.testing.expectApproxEqAbs(@as(f32, 1), fade.at(at_ms(0), 100, .linear), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), fade.at(at_ms(50), 100, .linear), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), fade.at(at_ms(100), 100, .linear), 0.001);

    try std.testing.expect(fade.done(at_ms(100), 100));
}

test "retargeting to the current goal is a no-op" {
    var fade: Fade = .{ .settled = 1 };
    fade.retarget(0, at_ms(0), 100, .linear);

    fade.retarget(0, at_ms(50), 100, .linear);
    try std.testing.expect(fade.done(at_ms(100), 100));
}

test "retargeting mid-flight uses the actual curve, not linear" {
    var fade: Fade = .{ .settled = 0 };
    fade.retarget(1, at_ms(0), 100, .ease_out);

    const halfway_eased = fade.at(at_ms(50), 100, .ease_out);
    try std.testing.expect(halfway_eased != 0.5);

    fade.retarget(0, at_ms(50), 100, .ease_out);
    try std.testing.expectApproxEqAbs(halfway_eased, fade.at(at_ms(50), 100, .ease_out), 0.001);
}

test "sub-millisecond time advances an animation" {
    var fade: Fade = .{ .settled = 0 };
    fade.retarget(1, at_ms(0), 10, .linear);

    try std.testing.expectApproxEqAbs(@as(f32, 0.6944), fade.at(.fromMicros(6944), 10, .linear), 0.0001);
    try std.testing.expect(!fade.done(.fromMicros(9999), 10));
    try std.testing.expect(fade.done(.fromMicros(10_000), 10));
}

test "startedAt is the retarget time while moving, null once settled" {
    var lerp: Lerp = .zero;
    try std.testing.expectEqual(@as(?Instant, null), lerp.startedAt());
    lerp.retarget(.{ .x = 10, .y = 0 }, at_ms(500), 100, .linear);
    try std.testing.expectEqual(@as(?Instant, at_ms(500)), lerp.startedAt());
    lerp.settle();
    try std.testing.expectEqual(@as(?Instant, null), lerp.startedAt());

    var fade: Fade = .{ .settled = 0 };
    fade.retarget(1, at_ms(7), 100, .linear);
    try std.testing.expectEqual(@as(?Instant, at_ms(7)), fade.startedAt());
}

const std = @import("std");
const linux = std.os.linux;

pub const env_key = "DELTA_SPAWN";

pub const Target = union(enum) {
    workspace: u32,
    scratchpad,
};

pub const Origin = struct {
    token: u32,
    pid: i32,
    target: Target,
    issued: i64,
    deadline: i64,
    windows: u32 = 0,
    placed: bool = false,

    fn live(origin: Origin, now: i64) bool {
        return origin.deadline > now;
    }
};

pub const Match = struct {
    token: u32,
    target: Target,
    via: Via,
    action: Action,

    pub const Via = enum { env, sid };
    pub const Action = enum { place, candidate, ambiguous };
};

pub const Registry = struct {
    entries: [capacity]Origin = undefined,
    len: usize = 0,
    last_token: u32 = 0,

    pub const capacity = 64;

    pub fn nextToken(r: *Registry) u32 {
        r.last_token +%= 1;
        if (r.last_token == 0) r.last_token = 1;
        return r.last_token;
    }

    pub fn add(r: *Registry, origin: Origin, now: i64) void {
        r.prune(now);
        if (r.len == capacity) r.removeAt(0);
        r.entries[r.len] = origin;
        r.len += 1;
    }

    pub fn prune(r: *Registry, now: i64) void {
        var kept: usize = 0;
        for (r.entries[0..r.len]) |origin| {
            if (!origin.live(now) and origin.windows == 0) continue;
            r.entries[kept] = origin;
            kept += 1;
        }
        r.len = kept;
    }

    pub fn byToken(r: *Registry, token: u32) ?*Origin {
        for (r.entries[0..r.len]) |*origin| {
            if (origin.token == token) return origin;
        }
        return null;
    }

    pub fn bySession(r: *Registry, sid: i32) ?*Origin {
        for (r.entries[0..r.len]) |*origin| {
            if (origin.pid == sid) return origin;
        }
        return null;
    }

    /// A window counts as placed by `token` (a hand-off candidate moved there).
    pub fn claim(r: *Registry, token: u32) void {
        const origin = r.byToken(token) orelse return;
        origin.windows += 1;
        origin.placed = true;
    }

    /// An active launch other than `except`, issued after `since`, that
    /// hasn't placed a window yet.
    pub fn unresolvedSince(r: *const Registry, since: i64, now: i64, except: u32) bool {
        for (r.entries[0..r.len]) |origin| {
            if (origin.token == except or origin.placed) continue;
            if (origin.live(now) and origin.issued > since) return true;
        }
        return false;
    }

    pub fn release(r: *Registry, token: u32, now: i64, timeout: u32) ?Target {
        const origin = r.byToken(token) orelse return null;
        origin.windows -|= 1;
        if (origin.windows != 0) return null;
        origin.deadline = @max(origin.deadline, now + timeout);
        return origin.target;
    }

    fn removeAt(r: *Registry, i: usize) void {
        std.mem.copyForwards(Origin, r.entries[i .. r.len - 1], r.entries[i + 1 .. r.len]);
        r.len -= 1;
    }

    /// Which pending spawn, if any, started a window from `pid`. A placing
    /// match counts as one of the origin's windows: `release` it on close.
    /// `established`: when the earliest other open window of `pid` mapped.
    pub fn lookup(r: *Registry, pid: i32, now: i64, established: ?i64) ?Match {
        r.prune(now);
        if (r.len == 0 or pid <= 0) return null;

        var via: Match.Via = .env;
        const origin = found: {
            if (environToken(pid)) |token| {
                if (r.byToken(token)) |origin| break :found origin;
            }
            via = .sid;
            if (sessionId(pid)) |sid| {
                if (r.bySession(sid)) |origin| break :found origin;
            }
            return null;
        };
        const action: Match.Action = action: {
            if (established) |since| {
                if (r.unresolvedSince(since, now, origin.token)) break :action .ambiguous;
            }
            break :action if (origin.live(now)) .place else .candidate;
        };
        if (action == .place) {
            origin.windows += 1;
            origin.placed = true;
        }
        return .{ .token = origin.token, .target = origin.target, .via = via, .action = action };
    }
};

pub const EnvScanner = struct {
    state: union(enum) {
        key: usize,
        skip,
        value: struct { acc: u32, digits: bool },
    } = .{ .key = 0 },

    const prefix = env_key ++ "=";

    pub fn feed(s: *EnvScanner, bytes: []const u8) ?u32 {
        for (bytes) |b| switch (s.state) {
            .key => |i| {
                if (b == 0) {
                    s.state = .{ .key = 0 };
                } else if (b == prefix[i]) {
                    s.state = if (i + 1 == prefix.len)
                        .{ .value = .{ .acc = 0, .digits = false } }
                    else
                        .{ .key = i + 1 };
                } else {
                    s.state = .skip;
                }
            },
            .skip => if (b == 0) {
                s.state = .{ .key = 0 };
            },
            .value => |*v| {
                if (b == 0) {
                    if (v.digits) return v.acc;
                    s.state = .{ .key = 0 };
                } else if (digit(b)) |d| {
                    const mul = @mulWithOverflow(v.acc, 10);
                    const sum = @addWithOverflow(mul[0], d);
                    if (mul[1] != 0 or sum[1] != 0) {
                        s.state = .skip;
                    } else {
                        v.* = .{ .acc = sum[0], .digits = true };
                    }
                } else {
                    s.state = .skip;
                }
            },
        };
        return null;
    }

    /// End of input: a last entry without its NUL still counts.
    pub fn finish(s: *const EnvScanner) ?u32 {
        return switch (s.state) {
            .value => |v| if (v.digits) v.acc else null,
            else => null,
        };
    }

    fn digit(b: u8) ?u32 {
        return if (b >= '0' and b <= '9') b - '0' else null;
    }
};

pub fn parseSession(stat: []const u8) ?i32 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    // state, ppid, pgrp, session
    for (0..3) |_| _ = fields.next() orelse return null;
    const field = fields.next() orelse return null;
    return std.fmt.parseInt(i32, field, 10) catch null;
}

fn environToken(pid: i32) ?u32 {
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/environ", .{pid}, 0) catch return null;
    const fd = open(path) orelse return null;
    defer _ = linux.close(fd);

    var scanner: EnvScanner = .{};
    var buf: [4096]u8 = undefined;
    var left: usize = 4 << 20;
    while (left > 0) {
        const n = read(fd, buf[0..@min(buf.len, left)]) orelse return null;
        if (n == 0) break;
        if (scanner.feed(buf[0..n])) |token| return token;
        left -= n;
    }
    return scanner.finish();
}

fn sessionId(pid: i32) ?i32 {
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const fd = open(path) orelse return null;
    defer _ = linux.close(fd);

    var buf: [1024]u8 = undefined;
    const n = read(fd, &buf) orelse return null;
    return parseSession(buf[0..n]);
}

fn open(path: [*:0]const u8) ?linux.fd_t {
    while (true) {
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return null,
        }
    }
}

fn read(fd: linux.fd_t, buf: []u8) ?usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return null,
        }
    }
}

const testing = std.testing;

test "the token is found in any entry, split across chunks anywhere" {
    const env = "PATH=/bin\x00DELTA_SPAWN=1234\x00HOME=/h\x00";
    for (0..env.len) |cut| {
        var s: EnvScanner = .{};
        const first = s.feed(env[0..cut]);
        const token = first orelse s.feed(env[cut..]) orelse s.finish();
        try testing.expectEqual(@as(?u32, 1234), token);
    }
}

test "lookalike keys and malformed values are not tokens" {
    var s: EnvScanner = .{};
    try testing.expectEqual(@as(?u32, null), s.feed(
        "XDELTA_SPAWN=1\x00DELTA_SPAWNS=2\x00DELTA_SPAWN=\x00DELTA_SPAWN=3x\x00" ++
            "DELTA_SPAWN=99999999999\x00FOO=DELTA_SPAWN=4\x00",
    ));
    try testing.expectEqual(@as(?u32, null), s.finish());
}

test "a malformed entry does not hide a later good one" {
    var s: EnvScanner = .{};
    try testing.expectEqual(@as(?u32, 7), s.feed("DELTA_SPAWN=x\x00DELTA_SPAWN=7\x00"));
}

test "a last entry without its NUL still counts" {
    var s: EnvScanner = .{};
    try testing.expectEqual(@as(?u32, null), s.feed("A=b\x00DELTA_SPAWN=42"));
    try testing.expectEqual(@as(?u32, 42), s.finish());
}

test "the session id is read past a command name with spaces and parens" {
    try testing.expectEqual(@as(?i32, 4242), parseSession("4300 (sh) S 4242 4242 4242 0 -1 4194560 120\n"));
    try testing.expectEqual(@as(?i32, 9), parseSession("10 (we ird) (x)) R 1 5 9 0 -1\n"));
    try testing.expectEqual(@as(?i32, null), parseSession("10 (cut) R 1 5"));
    try testing.expectEqual(@as(?i32, null), parseSession("no paren at all"));
}

test "origins expire, and a full registry forgets the oldest" {
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .{ .workspace = 1 }, .issued = 0, .deadline = 50 }, 0);
    r.add(.{ .token = r.nextToken(), .pid = 200, .target = .scratchpad, .issued = 0, .deadline = 80 }, 0);

    try testing.expectEqual(Target{ .workspace = 1 }, r.byToken(1).?.target);
    try testing.expectEqual(Target.scratchpad, r.bySession(200).?.target);
    try testing.expectEqual(@as(?*Origin, null), r.byToken(3));

    r.prune(50);
    try testing.expectEqual(@as(?*Origin, null), r.byToken(1));
    try testing.expectEqual(@as(usize, 1), r.len);

    for (0..Registry.capacity) |i| {
        r.add(.{ .token = r.nextToken(), .pid = @intCast(1000 + i), .target = .{ .workspace = 2 }, .issued = 60, .deadline = 1000 }, 60);
    }
    try testing.expectEqual(@as(usize, Registry.capacity), r.len);
    try testing.expectEqual(@as(?*Origin, null), r.byToken(2));
    try testing.expect(r.byToken(3) != null);
}

test "placed windows keep an origin past its deadline; the last close re-arms it" {
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .{ .workspace = 3 }, .issued = 0, .deadline = 30 }, 0);
    // Two windows placed (updater + a second one), as `lookup` counts them.
    r.claim(1);
    r.claim(1);

    // Past the deadline: kept, but no longer placing.
    r.prune(500);
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expect(!r.byToken(1).?.live(500));

    // The first close is not a hand-off yet.
    try testing.expectEqual(@as(?Target, null), r.release(1, 500, 30));
    try testing.expect(!r.byToken(1).?.live(500));

    // The last close is: it reports the target and re-arms.
    try testing.expectEqual(Target{ .workspace = 3 }, r.release(1, 510, 30).?);
    try testing.expect(r.byToken(1).?.live(520));
    r.prune(540);
    try testing.expectEqual(@as(usize, 0), r.len);
}

test "a release never shortens the deadline or underflows" {
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .scratchpad, .issued = 0, .deadline = 1000, .windows = 1 }, 0);
    try testing.expect(r.release(1, 10, 30) != null);
    try testing.expectEqual(@as(i64, 1000), r.entries[0].deadline);
    _ = r.release(1, 20, 30);
    try testing.expectEqual(@as(u32, 0), r.entries[0].windows);
    try testing.expectEqual(@as(?Target, null), r.release(99, 20, 30));
}

test "only a newer launch that hasn't shown a window makes a window ambiguous" {
    var r: Registry = .{};
    // A: the running instance's launch, window mapped at 10.
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .{ .workspace = 1 }, .issued = 0, .deadline = 30 }, 0);
    r.claim(1);
    try testing.expect(!r.unresolvedSince(10, 12, 1));

    // B: launched at 15 from another workspace, no window yet.
    r.add(.{ .token = r.nextToken(), .pid = 200, .target = .{ .workspace = 2 }, .issued = 15, .deadline = 45 }, 15);
    try testing.expect(r.unresolvedSince(10, 16, 1));
    // Not before the instance had a window, not for B itself, not once
    // expired.
    try testing.expect(!r.unresolvedSince(20, 16, 1));
    try testing.expect(!r.unresolvedSince(10, 16, 2));
    try testing.expect(!r.unresolvedSince(10, 45, 1));

    // Once B shows its own window, it no longer competes.
    r.claim(2);
    try testing.expect(!r.unresolvedSince(10, 16, 1));
}

test "a lookup with nothing pending reads nothing" {
    var r: Registry = .{};
    try testing.expectEqual(@as(?Match, null), r.lookup(std.os.linux.getpid(), 0, null));
}

test "a live process's own environment and session are readable" {
    const self = std.os.linux.getpid();
    try testing.expect(sessionId(self) != null);
    _ = environToken(self);
}

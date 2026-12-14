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
    name: Name = .{},
    rearmed: ?i64 = null,
    windows: u32 = 0,
    placed: bool = false,

    fn live(origin: Origin, now: i64) bool {
        return origin.deadline > now;
    }

    fn armed(origin: Origin) i64 {
        return origin.rearmed orelse origin.issued;
    }
};

/// A program name for telling launches of different apps apart: basename,
/// lowercase, no leading '.', no `-wrapped` (NixOS) or `-bin` suffix. Empty =
/// unknown (a wrapper launcher), which matches anything.
pub const Name = struct {
    buf: [16]u8 = undefined,
    len: u8 = 0,

    const wrappers = [_][]const u8{
        "sh",         "bash",     "dash",     "zsh",         "fish",   "env",
        "uwsm",       "app2unit", "flatpak",  "systemd-run", "setsid", "nohup",
        "gtk-launch", "dex",      "xdg-open",
    };

    pub fn init(raw: []const u8) Name {
        var s = raw[if (std.mem.lastIndexOfScalar(u8, raw, '/')) |i| i + 1 else 0..];
        s = std.mem.trimStart(u8, s, ".");
        if (std.mem.indexOf(u8, s, "-wrap")) |i| s = s[0..i];
        if (std.mem.endsWith(u8, s, "-bin")) s = s[0 .. s.len - 4];
        var name: Name = .{};
        for (s[0..@min(s.len, name.buf.len)]) |c| {
            name.buf[name.len] = std.ascii.toLower(c);
            name.len += 1;
        }
        return name;
    }

    /// The app a launch's argv runs; unknown behind a wrapper launcher.
    pub fn ofLaunch(argv: []const []const u8) Name {
        const name = init(argv[0]);
        for (wrappers) |w| {
            if (std.mem.eql(u8, name.slice(), w)) return .{};
        }
        return name;
    }

    pub fn slice(name: *const Name) []const u8 {
        return name.buf[0..name.len];
    }

    /// Equal, or one a prefix (3+ bytes) of the other: foot ~ footclient,
    /// zen ~ zen-beta.
    fn related(a: Name, b: Name) bool {
        const short = @min(a.len, b.len);
        if (short == 0) return false;
        if (a.len != b.len and short < 3) return false;
        return std.mem.eql(u8, a.buf[0..short], b.buf[0..short]);
    }
};

/// What a window's process goes by: its app_id (and the last part of a
/// reverse-DNS one) and its `/proc` comm.
pub const Names = struct {
    items: [3]Name = undefined,
    len: usize = 0,

    pub fn init(app_id: ?[]const u8, comm: ?[]const u8) Names {
        var names: Names = .{};
        if (app_id) |id| {
            names.add(Name.init(id));
            if (std.mem.lastIndexOfScalar(u8, id, '.')) |i| names.add(Name.init(id[i + 1 ..]));
        }
        if (comm) |c| names.add(Name.init(c));
        return names;
    }

    fn add(names: *Names, name: Name) void {
        if (name.len == 0) return;
        names.items[names.len] = name;
        names.len += 1;
    }

    /// Could `launch` have started this app? Unknown on either side: yes.
    pub fn match(names: *const Names, launch: Name) bool {
        if (launch.len == 0 or names.len == 0) return true;
        for (names.items[0..names.len]) |name| {
            if (name.related(launch)) return true;
        }
        return false;
    }
};

pub const Match = struct {
    token: u32,
    target: Target,
    via: Via,
    action: Action,

    pub const Via = enum { env, sid };
    pub const Action = enum { place, candidate, ambiguous, predates };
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

    /// An active launch of the same app (`names`) other than `except`,
    /// issued after `since`, that hasn't placed a window yet.
    pub fn unresolvedSince(r: *const Registry, since: i64, now: i64, except: u32, names: *const Names) bool {
        for (r.entries[0..r.len]) |origin| {
            if (origin.token == except or origin.placed) continue;
            if (origin.live(now) and origin.issued > since and names.match(origin.name)) return true;
        }
        return false;
    }

    /// One of `token`'s windows closed. The last one re-arms it if its
    /// process is going away (`rearm`), and then returns the target.
    pub fn release(r: *Registry, token: u32, now: i64, timeout: u32, rearm: bool) ?Target {
        const origin = r.byToken(token) orelse return null;
        origin.windows -|= 1;
        if (origin.windows != 0 or !rearm) return null;
        origin.deadline = @max(origin.deadline, now + timeout);
        origin.rearmed = now;
        return origin.target;
    }

    fn removeAt(r: *Registry, i: usize) void {
        std.mem.copyForwards(Origin, r.entries[i .. r.len - 1], r.entries[i + 1 .. r.len]);
        r.len -= 1;
    }

    /// Which pending spawn, if any, started a window from `pid`. A placing
    /// match counts as one of the origin's windows: `release` it on close.
    /// `established`: when the earliest other open window of `pid` mapped.
    pub fn lookup(r: *Registry, pid: i32, now: i64, established: ?i64, app_id: ?[]const u8) ?Match {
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
                var comm_buf: [16]u8 = undefined;
                const names: Names = .init(app_id, readComm(pid, &comm_buf));
                if (r.unresolvedSince(since, now, origin.token, &names)) break :action .ambiguous;
                if (origin.live(now) and since < origin.armed()) break :action .predates;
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

fn readComm(pid: i32, buf: *[16]u8) ?[]const u8 {
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/comm", .{pid}, 0) catch return null;
    const fd = open(path) orelse return null;
    defer _ = linux.close(fd);

    const n = read(fd, buf) orelse return null;
    return std.mem.trimEnd(u8, buf[0..n], "\n");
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
    try testing.expectEqual(@as(?Target, null), r.release(1, 500, 30, true));
    try testing.expect(!r.byToken(1).?.live(500));

    // The last close is: it reports the target and re-arms.
    try testing.expectEqual(Target{ .workspace = 3 }, r.release(1, 510, 30, true).?);
    try testing.expect(r.byToken(1).?.live(520));
    r.prune(540);
    try testing.expectEqual(@as(usize, 0), r.len);
}

test "a release never shortens the deadline or underflows" {
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .scratchpad, .issued = 0, .deadline = 1000, .windows = 1 }, 0);
    try testing.expect(r.release(1, 10, 30, true) != null);
    try testing.expectEqual(@as(i64, 1000), r.entries[0].deadline);
    _ = r.release(1, 20, 30, true);
    try testing.expectEqual(@as(u32, 0), r.entries[0].windows);
    try testing.expectEqual(@as(?Target, null), r.release(99, 20, 30, true));
}

test "only a newer launch that hasn't shown a window makes a window ambiguous" {
    var r: Registry = .{};
    const any: Names = .{};
    // A: the running instance's launch, window mapped at 10.
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .{ .workspace = 1 }, .issued = 0, .deadline = 30 }, 0);
    r.claim(1);
    try testing.expect(!r.unresolvedSince(10, 12, 1, &any));

    // B: launched at 15 from another workspace, no window yet.
    r.add(.{ .token = r.nextToken(), .pid = 200, .target = .{ .workspace = 2 }, .issued = 15, .deadline = 45 }, 15);
    try testing.expect(r.unresolvedSince(10, 16, 1, &any));
    // Not before the instance had a window, not for B itself, not once
    // expired.
    try testing.expect(!r.unresolvedSince(20, 16, 1, &any));
    try testing.expect(!r.unresolvedSince(10, 16, 2, &any));
    try testing.expect(!r.unresolvedSince(10, 45, 1, &any));

    // Once B shows its own window, it no longer competes.
    r.claim(2);
    try testing.expect(!r.unresolvedSince(10, 16, 1, &any));
}

test "a closing window whose process lives on doesn't re-arm" {
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .{ .workspace = 3 }, .issued = 0, .deadline = 30 }, 0);
    r.claim(1);
    try testing.expectEqual(@as(?Target, null), r.release(1, 500, 30, false));
    r.prune(500);
    try testing.expectEqual(@as(usize, 0), r.len);
}

test "program names: wrappers, suffixes, case, prefixes" {
    const n = Name.init;
    try testing.expectEqualStrings("firefox", n("/nix/store/x/bin/.firefox-wrapped").slice());
    try testing.expectEqualStrings("firefox", n(".firefox-wrappe").slice()); // comm, 15 bytes
    try testing.expectEqualStrings("discord", n("Discord").slice());
    try testing.expectEqualStrings("steam", n("steam-bin").slice());
    try testing.expectEqual(@as(u8, 16), n("a-very-long-program-name").len);
    try testing.expectEqual(@as(u8, 0), Name.ofLaunch(&.{ "uwsm", "app", "--", "zen" }).len);
    try testing.expectEqualStrings("zen", Name.ofLaunch(&.{"/run/current-system/sw/bin/zen"}).slice());

    const foot: Names = .init("foot", "foot");
    try testing.expect(foot.match(n("footclient")));
    try testing.expect(!foot.match(n("wpctl")));
    try testing.expect(foot.match(.{}));
    try testing.expect((Names{}).match(n("wpctl")));
    // Short names must be equal, not just a prefix.
    try testing.expect(!(Names.init("qbittorrent", null)).match(n("qb")));
    try testing.expect((Names.init("qb", null)).match(n("qb")));

    const discord: Names = .init("com.discordapp.Discord", "Discord");
    try testing.expect(discord.match(n("discord")));
    try testing.expect(!discord.match(n("wpctl")));
    const zen: Names = .init("zen-beta", ".zen-wrapped");
    try testing.expect(zen.match(n("zen")));
}

test "a launch of another app doesn't make a window ambiguous" {
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = 100, .target = .{ .workspace = 1 }, .issued = 0, .deadline = 30, .name = .init("discord") }, 0);
    r.claim(1);
    r.add(.{ .token = r.nextToken(), .pid = 200, .target = .{ .workspace = 2 }, .issued = 15, .deadline = 45, .name = .init("wpctl") }, 15);
    const discord: Names = .init("discord", "Discord");
    try testing.expect(!r.unresolvedSince(10, 16, 1, &discord));
    r.add(.{ .token = r.nextToken(), .pid = 300, .target = .{ .workspace = 2 }, .issued = 16, .deadline = 46 }, 16);
    try testing.expect(r.unresolvedSince(10, 17, 1, &discord));
}

test "a re-armed launch doesn't place windows of a process that had some" {
    const self = std.os.linux.getpid();
    var r: Registry = .{};
    r.add(.{ .token = r.nextToken(), .pid = sessionId(self).?, .target = .{ .workspace = 4 }, .issued = 0, .deadline = 30 }, 0);
    r.claim(1);
    try testing.expect(r.release(1, 50, 30, true) != null);

    // Windows from before the re-arm: an app that outlived its launcher.
    try testing.expectEqual(Match.Action.predates, r.lookup(self, 60, 40, null).?.action);
    // A process whose windows all came after it: the hand-off's new app.
    try testing.expectEqual(Match.Action.place, r.lookup(self, 60, 55, null).?.action);
    try testing.expectEqual(Match.Action.place, r.lookup(self, 60, null, null).?.action);
}

test "a lookup with nothing pending reads nothing" {
    var r: Registry = .{};
    try testing.expectEqual(@as(?Match, null), r.lookup(std.os.linux.getpid(), 0, null, null));
}

test "a live process's own environment and session are readable" {
    const self = std.os.linux.getpid();
    try testing.expect(sessionId(self) != null);
    _ = environToken(self);
}

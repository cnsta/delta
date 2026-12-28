const std = @import("std");
const posix = std.posix;
const wm = &@import("Delta.zig").instance;
const Workspace = @import("Workspace.zig");
const spawnorigin = @import("util/spawnorigin.zig");
const log = std.log.scoped(.action);

const default_path = "/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin";

pub const Options = struct {
    origin: bool = true,
};

pub fn spawn(argv: []const []const u8) void {
    spawnWith(argv, .{});
}

pub fn spawnWith(argv: []const []const u8, options: Options) void {
    std.debug.assert(argv.len > 0);

    var arena = std.heap.ArenaAllocator.init(wm.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const child_argv = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return oom(argv[0]);
    for (argv, 0..) |arg, i| {
        const dup = a.dupeSentinel(u8, arg, 0) catch return oom(argv[0]);
        child_argv[i] = dup.ptr;
    }

    const origin = if (options.origin) originTarget() else null;
    const token = if (origin != null) wm.spawn_origins.nextToken() else null;
    const env_block = envBlock(a, token) catch return oom(argv[0]);
    const candidates = resolve(a, argv[0]) catch return oom(argv[0]);
    // For the child, which can't allocate or lock anything.
    const failed = std.fmt.allocPrint(a, "error(action): cannot run {s}: ", .{argv[0]}) catch return oom(argv[0]);
    if (candidates.len == 0) {
        log.err("cannot spawn {s}: PATH is empty", .{argv[0]});
        return;
    }

    const rc = posix.system.fork();
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| {
            log.err("fork failed spawning {s}: {t}", .{ argv[0], err });
            return;
        },
    }

    if (rc != 0) {
        // The pid lets a window's `mapped … pid=` debug line be traced back
        // to the spawn that produced it.
        log.info("spawning {s} (pid {d})", .{ argv[0], rc });
        if (origin) |target| wm.spawn_origins.add(.{
            .token = token.?,
            .pid = @intCast(rc),
            .target = target,
            .issued = wm.millis(),
            .deadline = wm.millis() + wm.config.spawn.origin_timeout_ms,
            .name = .ofLaunch(argv),
        }, wm.millis());
        return;
    }
    _ = std.c.setsid();
    var empty = posix.sigemptyset();
    _ = posix.system.sigprocmask(posix.SIG.SETMASK, &empty, null);
    const dfl: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = empty,
        .flags = 0,
    };
    posix.sigaction(posix.SIG.PIPE, &dfl, null);

    // river hands delta a few fds without FD_CLOEXEC (its udmabuf and an
    // llvmpipe memfd). Keep them, and anything of delta's own, out of the
    // programs it starts.
    const linux = std.os.linux;
    _ = linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });

    // NOENT only means it isn't in that directory.
    var reason: posix.E = .NOENT;
    for (candidates) |path| {
        const err = posix.errno(posix.system.execve(path, child_argv.ptr, env_block.ptr));
        if (err != .NOENT and err != .NOTDIR) reason = err;
    }

    const why = switch (reason) {
        .NOENT => "not found\n",
        .ACCES => "permission denied\n",
        else => "exec failed\n",
    };
    _ = linux.write(2, failed.ptr, failed.len);
    _ = linux.write(2, why.ptr, why.len);
    // Not exit(): that would run delta's own exit handlers.
    std.c._exit(127);
}

fn originTarget() ?spawnorigin.Target {
    const config = wm.config.spawn;
    if (!config.origin_workspace or config.origin_timeout_ms == 0) return null;

    const ws: *Workspace = blk: {
        if (wm.activeSeat()) |seat| {
            if (seat.output) |output| break :blk output.activeWorkspace();
        }
        const output = wm.outputs.first() orelse return null;
        break :blk output.workspace;
    };
    if (ws == &wm.scratchpad) return .scratchpad;
    return .{ .workspace = ws.id };
}

fn envBlock(a: std.mem.Allocator, token: ?u32) ![:null]const ?[*:0]const u8 {
    const base = (try wm.child_env.createPosixBlock(a, .{})).slice;
    const t = token orelse return base;

    const out = try a.allocSentinel(?[*:0]const u8, base.len + 1, null);
    @memcpy(out[0..base.len], base);
    out[base.len] = (try std.fmt.allocPrintSentinel(a, "{s}={d}", .{ spawnorigin.env_key, t }, 0)).ptr;
    return out;
}

fn resolve(a: std.mem.Allocator, name: []const u8) ![]const [*:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const dup = try a.dupeSentinel(u8, name, 0);
        const one = try a.alloc([*:0]const u8, 1);
        one[0] = dup.ptr;
        return one;
    }

    const path = wm.child_env.get("PATH") orelse default_path;
    var out: std.ArrayList([*:0]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;

        const joined = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
        try out.append(a, joined.ptr);
    }
    return out.items;
}

fn oom(name: []const u8) void {
    log.err("out of memory spawning {s}", .{name});
}

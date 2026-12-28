const std = @import("std");

const posix = std.posix;
const linux = std.os.linux;

const Watcher = @This();

const log = std.log.scoped(.default);

fd: posix.fd_t,

path: []const u8,

/// The config's directory, or the closest one above it that exists.
watch: i32 = -1,
/// `watch` is only waiting for the config's directory to appear.
waiting: bool = false,

const changes = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE;
/// The directory itself went away: a watch follows it, not its path.
const gone = linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;

/// Keeps `path`.
pub fn init(path: []const u8) ?Watcher {
    if (std.fs.path.basename(path).len == 0) return null;

    const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) {
        log.warn("cannot watch for config changes: E{t}", .{linux.errno(rc)});
        return null;
    }

    var watcher: Watcher = .{ .fd = @intCast(rc), .path = path };
    watcher.follow();
    if (watcher.watch < 0) {
        log.warn("cannot watch {s}", .{path});
        watcher.deinit();
        return null;
    }
    return watcher;
}

pub fn deinit(watcher: *Watcher) void {
    _ = std.c.close(watcher.fd);
    watcher.* = undefined;
}

/// Watches the config's directory, or what has to change for it to exist.
fn follow(watcher: *Watcher) void {
    const wanted = std.fs.path.dirname(watcher.path) orelse ".";
    // Again if the directory appeared before its parent was watched.
    for (0..8) |_| {
        var dir = wanted;
        while (!watcher.add(dir)) dir = std.fs.path.dirname(dir) orelse {
            watcher.watch = -1;
            return;
        };
        watcher.waiting = dir.len != wanted.len;
        if (!watcher.waiting or !exists(wanted)) return;
    }
}

fn add(watcher: *Watcher, dir: []const u8) bool {
    const dir_z = posix.toPosixPath(dir) catch return false;
    const rc = linux.inotify_add_watch(watcher.fd, &dir_z, changes | gone | linux.IN.ONLYDIR);
    if (linux.errno(rc) != .SUCCESS) return false;

    const old = watcher.watch;
    watcher.watch = @intCast(rc);
    if (old >= 0 and old != watcher.watch) _ = linux.inotify_rm_watch(watcher.fd, old);
    return true;
}

fn exists(path: []const u8) bool {
    const path_z = posix.toPosixPath(path) catch return false;
    return linux.errno(linux.access(&path_z, 0)) == .SUCCESS;
}

/// Reads what happened. True if the config may have changed.
pub fn drain(watcher: *Watcher) bool {
    const Event = linux.inotify_event;

    var buffer: [4096]u8 align(@alignOf(Event)) = undefined;
    var changed = false;
    var moved = false;

    while (true) {
        const n = posix.read(watcher.fd, &buffer) catch |err| switch (err) {
            error.WouldBlock => break,
            else => {
                log.err("config watch failed, giving up: {t}", .{err});
                _ = std.c.close(watcher.fd);
                watcher.fd = -1;
                return changed;
            },
        };
        if (n == 0) break;

        var offset: usize = 0;
        while (offset + @sizeOf(Event) <= n) {
            const event: *const Event = @ptrCast(@alignCast(&buffer[offset]));
            offset += @sizeOf(Event) + event.len;
            if (event.wd != watcher.watch) continue;

            if (event.mask & gone != 0 or watcher.waiting) moved = true;
            if (event.getName()) |name| {
                if (std.mem.eql(u8, name, std.fs.path.basename(watcher.path))) changed = true;
            }
        }
    }

    if (moved) {
        watcher.follow();
        // It may have come with a config in it.
        changed = !watcher.waiting and watcher.watch >= 0;
    }
    return changed;
}

const testing = std.testing;

test "follows the config's directory as it comes and goes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ root, "a", "delta", "config.zon" });
    defer testing.allocator.free(path);

    var watcher = Watcher.init(path).?;
    defer watcher.deinit();
    try testing.expect(watcher.waiting);
    try testing.expect(!watcher.drain());

    // An unrelated file, then one directory at a time.
    try tmp.dir.writeFile(io, .{ .sub_path = "config.zon", .data = "" });
    try testing.expect(!watcher.drain());
    try tmp.dir.createDir(io, "a", .default_dir);
    try testing.expect(!watcher.drain());
    try testing.expect(watcher.waiting);
    try tmp.dir.createDir(io, "a/delta", .default_dir);
    try testing.expect(watcher.drain());
    try testing.expect(!watcher.waiting);

    try tmp.dir.writeFile(io, .{ .sub_path = "a/delta/other", .data = "" });
    try testing.expect(!watcher.drain());
    try tmp.dir.writeFile(io, .{ .sub_path = "a/delta/config.zon", .data = ".{}" });
    try testing.expect(watcher.drain());

    // Replaced as a whole: the old one must not count any more.
    try tmp.dir.rename("a/delta", tmp.dir, "a/old", io);
    try testing.expect(!watcher.drain());
    try testing.expect(watcher.waiting);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/old/config.zon", .data = "" });
    try testing.expect(!watcher.drain());
    try tmp.dir.createDir(io, "a/delta", .default_dir);
    try testing.expect(watcher.drain());
    try tmp.dir.writeFile(io, .{ .sub_path = "a/delta/config.zon", .data = ".{}" });
    try testing.expect(watcher.drain());
}

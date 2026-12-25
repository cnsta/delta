const std = @import("std");

const linux = std.os.linux;
const posix = std.posix;

const protocol = @import("ipc/protocol.zig");
const Action = @import("input/action.zig").Action;
const syscall = @import("util/syscall.zig");

const usage =
    \\usage: delctl [--json] <command>
    \\
    \\commands:
    \\  outputs       outputs, their modes and vrr, and each one's workspace
    \\  workspaces    every workspace that exists
    \\  windows       every window delta knows about
    \\  layers        inferred bar/exclusion margins per output
    \\  focused       the focused window, if any
    \\  version       delta's version
    \\  stats [--reset]
    \\                manage/render timings and counters since the last
    \\                reset; --reset zeroes them after printing
    \\  watch         follow state changes until interrupted
    \\  notice <text>
    \\                show a short message on the focused window
    \\  action <name> [args]
    \\                run a keybinding action, `delctl action` lists them
    \\
    \\options:
    \\  --json        print delta's reply verbatim instead of a table
    \\
    \\delctl finds delta through $DELTA_SOCKET, falling back to
    \\$XDG_RUNTIME_DIR/delta-$WAYLAND_DISPLAY.sock.
    \\
;

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| switch (err) {
        error.ConnectionResetByPeer, error.ConnectionClosed => {
            try write(2, "delctl: delta closed the connection\n");
            std.process.exit(1);
        },
        else => return err,
    };
}

fn run(init: std.process.Init) !void {
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);

    var json = false;
    var reset = false;
    var command: ?[]const u8 = null;
    var rest: []const []const u8 = &.{};

    for (args[1..], 1..) |arg, i| {
        if (command != null and takesRest(command.?)) {
            // The rest belongs to the command, flags included, so that
            // `delctl action spawn foot -e htop` means what it says.
            rest = args[i..];
            break;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--reset") and command != null and std.mem.eql(u8, command.?, "stats")) {
            reset = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try write(1, usage);
            return;
        } else if (command == null) {
            command = arg;
        } else {
            try write(2, "delctl: too many arguments\n");
            std.process.exit(2);
        }
    }

    const cmd = command orelse {
        try write(2, usage);
        std.process.exit(2);
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request: protocol.Request = if (std.mem.eql(u8, cmd, "action"))
        try actionRequest(rest)
    else if (std.mem.eql(u8, cmd, "notice"))
        .{ .notice = .{ .text = try std.mem.join(arena, " ", rest) } }
    else if (std.mem.eql(u8, cmd, "stats"))
        .{ .stats = .{ .reset = reset } }
    else
        requestFor(cmd) orelse {
            try write(2, "delctl: unknown command\n\n");
            try write(2, usage);
            std.process.exit(2);
        };

    const fd = try connect(arena, init.environ_map);
    defer _ = std.c.close(fd);

    const line = try std.json.Stringify.valueAlloc(arena, request, .{});
    try write(fd, line);
    try write(fd, "\n");

    var reader: LineReader = .{ .fd = fd };

    if (std.mem.eql(u8, cmd, "watch")) return watch(arena, &reader);

    const reply = try reader.next(arena) orelse return error.ConnectionClosed;

    if (json) {
        try write(1, reply);
        try write(1, "\n");
        return;
    }

    try render(arena, reply);
}

fn takesRest(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "action") or std.mem.eql(u8, cmd, "notice");
}

fn requestFor(cmd: []const u8) ?protocol.Request {
    if (std.mem.eql(u8, cmd, "outputs")) return .outputs;
    if (std.mem.eql(u8, cmd, "workspaces")) return .workspaces;
    if (std.mem.eql(u8, cmd, "windows")) return .windows;
    if (std.mem.eql(u8, cmd, "layers")) return .layers;
    if (std.mem.eql(u8, cmd, "focused")) return .focused_window;
    if (std.mem.eql(u8, cmd, "version")) return .version;
    if (std.mem.eql(u8, cmd, "watch")) return .event_stream;
    return null;
}

fn actionRequest(args: []const []const u8) !protocol.Request {
    if (args.len == 0) {
        try write(1, "actions:\n" ++ Action.listing);
        std.process.exit(0);
    }

    const action = Action.fromArgs(args) catch |err| {
        try write(2, switch (err) {
            error.UnknownAction => "delctl: unknown action\n\n",
            error.MissingArgument => "delctl: missing argument\n\n",
            error.InvalidArgument => "delctl: invalid argument\n\n",
            error.TooManyArguments => "delctl: too many arguments\n\n",
        });
        try write(2, "actions:\n" ++ Action.listing);
        std.process.exit(2);
    };

    return .{ .action = action };
}

// -- connection ----------------------------------------------------------

fn connect(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) !posix.fd_t {
    const path = try socketPath(arena, environ) orelse {
        try write(2, "delctl: cannot locate delta's socket; is delta running?\n");
        std.process.exit(1);
    };

    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);

    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (syscall.failed(fd_rc)) return error.SocketFailed;
    const fd: posix.fd_t = @intCast(fd_rc);
    errdefer _ = std.c.close(fd);

    const addr_len: linux.socklen_t = @intCast(@sizeOf(linux.sa_family_t) + path.len + 1);

    if (syscall.failed(linux.connect(fd, @ptrCast(&addr), addr_len))) {
        try write(2, "delctl: cannot connect to delta; is it running?\n");
        std.process.exit(1);
    }

    return fd;
}

/// `$DELTA_SOCKET`, or the same path delta derives.
/// The fallback matters for anything delta did not spawn
fn socketPath(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) !?[]const u8 {
    if (environ.get("DELTA_SOCKET")) |path| {
        if (path.len > 0) return path;
    }

    const dir = environ.get("XDG_RUNTIME_DIR") orelse return null;
    const display = environ.get("WAYLAND_DISPLAY") orelse return null;

    return try std.fmt.allocPrint(arena, "{s}/delta-{s}.sock", .{ dir, display });
}

const LineReader = struct {
    fd: posix.fd_t,
    buf: std.ArrayList(u8) = .empty,
    start: usize = 0,

    const chunk = 64 * 1024;

    fn next(r: *LineReader, arena: std.mem.Allocator) !?[]const u8 {
        while (true) {
            if (std.mem.indexOfScalarPos(u8, r.buf.items, r.start, '\n')) |end| {
                const line = r.buf.items[r.start..end];
                r.start = end + 1;
                return line;
            }

            const rest = r.buf.items.len - r.start;
            std.mem.copyForwards(u8, r.buf.items[0..rest], r.buf.items[r.start..]);
            r.buf.shrinkRetainingCapacity(rest);
            r.start = 0;

            try r.buf.ensureUnusedCapacity(arena, chunk);
            const n = try posix.read(r.fd, r.buf.unusedCapacitySlice());
            if (n == 0) return null;
            r.buf.items.len += n;
        }
    }
};

fn watch(arena: std.mem.Allocator, reader: *LineReader) !void {
    const first = try reader.next(arena) orelse return error.ConnectionClosed;
    if (std.mem.startsWith(u8, first, "{\"err\"")) return render(arena, first);

    while (try reader.next(arena)) |line| {
        try write(1, line);
        try write(1, "\n");
    }
}

// -- output --------------------------------------------------------------

fn render(arena: std.mem.Allocator, reply_json: []const u8) !void {
    const parsed = std.json.parseFromSliceLeaky(
        protocol.Reply,
        arena,
        reply_json,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        var msg: std.ArrayList(u8) = .empty;
        try msg.print(arena, "delctl: could not parse delta's reply: {t}\n{s}\n", .{
            err, reply_json,
        });
        try write(2, msg.items);
        std.process.exit(1);
    };

    var out: std.ArrayList(u8) = .empty;
    const w = &out;

    switch (parsed) {
        .err => |message| {
            try w.appendSlice(arena, "error: ");
            try w.appendSlice(arena, message);
            try w.append(arena, '\n');
            try write(2, out.items);
            std.process.exit(1);
        },

        .ok => try w.appendSlice(arena, "ok\n"),

        .version => |v| {
            try w.appendSlice(arena, v);
            try w.append(arena, '\n');
        },

        .outputs => |list| {
            for (list, 0..) |output, i| {
                if (i > 0) try w.append(arena, '\n');
                try renderOutput(arena, w, output);
            }
        },

        .workspaces => |workspaces| {
            for (workspaces) |ws| {
                try w.print(arena, "{d}  {s}{s}{s}{s}\n", .{
                    ws.id,
                    ws.output orelse "-",
                    if (ws.active) "  active" else "",
                    if (ws.focused) "  focused" else "",
                    if (ws.populated) "" else "  empty",
                });
            }
        },

        .windows => |windows| {
            for (windows, 0..) |window, i| {
                if (i > 0) try w.append(arena, '\n');
                try renderWindow(arena, w, window);
            }
        },

        .focused_window => |window| {
            if (window) |win| {
                try renderWindow(arena, w, win);
            } else {
                try w.appendSlice(arena, "no focused window\n");
            }
        },

        .stats => |stats| try renderStats(arena, w, stats),

        .layers => |list| {
            for (list, 0..) |l, i| {
                if (i > 0) try w.append(arena, '\n');

                try w.print(arena, "{s}\n", .{l.output});
                try w.print(arena, "  top     {d}\n", .{l.top});
                try w.print(arena, "  bottom  {d}\n", .{l.bottom});
                try w.print(arena, "  left    {d}\n", .{l.left});
                try w.print(arena, "  right   {d}\n", .{l.right});
            }
        },
    }

    try write(1, out.items);
}

fn renderStats(arena: std.mem.Allocator, w: *std.ArrayList(u8), s: protocol.Stats) !void {
    try w.print(arena, "elapsed   {d:.1} s, {d} windows, {d} outputs", .{
        @as(f64, @floatFromInt(s.elapsed_ms)) / 1000,
        s.windows,
        s.outputs,
    });
    if (s.refresh > 0) try w.print(arena, ", fastest {d:.3} Hz", .{@as(f64, @floatFromInt(s.refresh)) / 1000});
    try w.append(arena, '\n');

    try w.print(arena, "wakeups   {d} ({d} timer), {d} manage_dirty, {d} animation frames\n", .{
        s.wakeups, s.timer_wakeups, s.manage_dirty, s.animation_frames,
    });
    try w.print(arena, "ipc       {d} publishes, {d} events\n", .{ s.ipc_publishes, s.ipc_events });
    try w.print(arena, "allocs    {d} ({d:.1} KiB), {d:.1} KiB live\n\n", .{
        s.allocs,
        @as(f64, @floatFromInt(s.alloc_bytes)) / 1024,
        @as(f64, @floatFromInt(s.live_bytes)) / 1024,
    });

    try w.appendSlice(arena, "µs                 count     mean      p50      p90      p99      max\n");
    inline for (.{ "manage", "render", "wake", "frame_interval", "reload" }) |name| {
        const t: protocol.Timing = @field(s, name);
        try w.print(arena, "{s:<14} {d:>9} {d:>8.1} {d:>8.1} {d:>8.1} {d:>8.1} {d:>8.1}\n", .{
            name, t.count, t.mean_us, t.p50_us, t.p90_us, t.p99_us, t.max_us,
        });
    }

    const p = s.phases;
    try w.print(arena, "\nmanage phases, mean µs: reap {d:.1}, seats {d:.1}, windows {d:.1}, arrange {d:.1}, sync {d:.1}, publish {d:.1}\n", .{
        p.reap_us, p.seats_us, p.windows_us, p.arrange_us, p.sync_us, p.publish_us,
    });
}

fn renderOutput(
    arena: std.mem.Allocator,
    w: *std.ArrayList(u8),
    output: protocol.OutputInfo,
) !void {
    try w.print(arena, "{s}{s}{s}\n", .{
        output.name,
        if (output.focused) "  (focused)" else "",
        if (output.enabled) "" else "  (disabled)",
    });

    if (output.description) |desc| try w.print(arena, "  {s}\n", .{desc});
    if (output.make) |make| try w.print(arena, "  make       {s}\n", .{make});
    if (output.model) |model| try w.print(arena, "  model      {s}\n", .{model});
    if (output.serial) |serial| try w.print(arena, "  serial     {s}\n", .{serial});
    if (output.physical) |p| try w.print(arena, "  physical   {d}x{d} mm\n", .{ p.width, p.height });

    if (output.enabled) {
        if (output.mode) |mode| {
            try w.print(arena, "  mode       {d}x{d}@", .{ mode.width, mode.height });
            try printRefresh(arena, w, mode.refresh);
            try w.appendSlice(arena, "Hz");
            if (isPreferred(output.modes, mode)) try w.appendSlice(arena, "  preferred");
            try w.append(arena, '\n');
        } else {
            try w.appendSlice(arena, "  mode       unknown\n");
        }

        try w.print(arena, "  logical    {d}x{d} at {d},{d}\n", .{
            output.width, output.height, output.x, output.y,
        });

        if (output.usable.width != output.width or
            output.usable.height != output.height)
        {
            try w.print(arena, "  usable     {d}x{d} at {d},{d}\n", .{
                output.usable.width,
                output.usable.height,
                output.usable.x,
                output.usable.y,
            });
        }

        if (output.fractional_scale) |scale| {
            try w.print(arena, "  scale      {d}\n", .{scale});
        } else {
            try w.print(arena, "  scale      {d}\n", .{output.scale});
        }

        if (!std.mem.eql(u8, output.transform, "normal")) {
            try w.print(arena, "  transform  {s}\n", .{output.transform});
        }

        if (output.adaptive_sync) |on| {
            try w.print(arena, "  vrr        {s}\n", .{if (on) "on" else "off"});
        }

        if (output.captured) |n| {
            if (n > 0) try w.print(arena, "  captured   {d} session(s)\n", .{n});
        }

        try w.print(arena, "  workspace  {?d}\n", .{output.workspace});
    }

    const groups = try groupModes(arena, output.modes);
    for (groups, 0..) |group, i| {
        try w.appendSlice(arena, if (i == 0) "  modes      " else "             ");
        try w.print(arena, "{d}x{d} ", .{ group.width, group.height });

        for (group.modes) |mode| {
            try w.append(arena, ' ');
            try printRefresh(arena, w, mode.refresh);
            if (mode.current) try w.append(arena, '*');
            if (mode.preferred) try w.append(arena, '+');
        }
        try w.append(arena, '\n');
    }
}

fn printRefresh(arena: std.mem.Allocator, w: *std.ArrayList(u8), refresh: i32) !void {
    const mhz: u32 = @intCast(@max(refresh, 0));
    try w.print(arena, "{d}.{d:0>3}", .{ mhz / 1000, mhz % 1000 });
}

fn isPreferred(modes: []const protocol.ModeInfo, mode: protocol.Mode) bool {
    for (modes) |m| {
        if (m.width == mode.width and m.height == mode.height and m.refresh == mode.refresh) {
            return m.preferred;
        }
    }
    return false;
}

const ModeGroup = struct {
    width: i32,
    height: i32,
    modes: []const protocol.ModeInfo,
};

fn groupModes(
    arena: std.mem.Allocator,
    modes: []const protocol.ModeInfo,
) ![]const ModeGroup {
    var groups: std.ArrayList(ModeGroup) = .empty;

    for (modes, 0..) |mode, i| {
        const seen = for (modes[0..i]) |earlier| {
            if (earlier.width == mode.width and earlier.height == mode.height) break true;
        } else false;
        if (seen) continue;

        var members: std.ArrayList(protocol.ModeInfo) = .empty;
        for (modes[i..]) |m| {
            if (m.width == mode.width and m.height == mode.height) try members.append(arena, m);
        }

        try groups.append(arena, .{
            .width = mode.width,
            .height = mode.height,
            .modes = members.items,
        });
    }

    return groups.items;
}

test "modes group by resolution in listed order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const groups = try groupModes(arena, &.{
        .{ .width = 2560, .height = 1440, .refresh = 239970, .preferred = true },
        .{ .width = 1920, .height = 1080, .refresh = 60000 },
        .{ .width = 2560, .height = 1440, .refresh = 143998, .current = true },
        .{ .width = 1920, .height = 1080, .refresh = 50000 },
    });

    try std.testing.expectEqual(@as(usize, 2), groups.len);
    try std.testing.expectEqual(@as(i32, 2560), groups[0].width);
    try std.testing.expectEqual(@as(usize, 2), groups[0].modes.len);
    try std.testing.expectEqual(@as(i32, 143998), groups[0].modes[1].refresh);
    try std.testing.expectEqual(@as(i32, 50000), groups[1].modes[1].refresh);
}

test "an output renders its modes and vrr state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.ArrayList(u8) = .empty;
    try renderOutput(arena, &out, .{
        .name = "DP-3",
        .description = null,
        .x = 0,
        .y = 0,
        .width = 2560,
        .height = 1440,
        .usable = .{ .x = 0, .y = 0, .width = 2560, .height = 1440 },
        .mode = .{ .width = 2560, .height = 1440, .refresh = 143998 },
        .scale = 1,
        .transform = "normal",
        .workspace = 1,
        .focused = true,
        .fractional_scale = 1,
        .adaptive_sync = false,
        .modes = &.{
            .{ .width = 2560, .height = 1440, .refresh = 239970, .preferred = true },
            .{ .width = 2560, .height = 1440, .refresh = 143998, .current = true },
            .{ .width = 1920, .height = 1080, .refresh = 60000 },
        },
    });

    try std.testing.expectEqualStrings(
        \\DP-3  (focused)
        \\  mode       2560x1440@143.998Hz
        \\  logical    2560x1440 at 0,0
        \\  scale      1
        \\  vrr        off
        \\  workspace  1
        \\  modes      2560x1440  239.970+ 143.998*
        \\             1920x1080  60.000
        \\
    , out.items);
}

fn renderWindow(
    arena: std.mem.Allocator,
    w: *std.ArrayList(u8),
    window: protocol.WindowInfo,
) !void {
    // identifier first, because it is what every other command takes as
    // an argument and the reason to run this at all is usually to find one.
    try w.print(arena, "{s}\n", .{window.id});
    try w.print(arena, "  app_id     {?s}\n", .{window.app_id});
    try w.print(arena, "  title      {?s}\n", .{window.title});

    try w.print(arena, "  workspace  {?d}", .{window.workspace});
    if (window.output) |output| try w.print(arena, " on {s}", .{output});
    try w.append(arena, '\n');

    if (window.geometry) |g| {
        try w.print(arena, "  at         {d},{d}\n", .{ g.x, g.y });
        try w.print(arena, "  size       {d}x{d}", .{ g.width, g.height });

        if (window.size) |s| {
            if (s.width != g.width or s.height != g.height) {
                try w.print(arena, "  (client {d}x{d})", .{ s.width, s.height });
            }
        }
        try w.append(arena, '\n');
    } else if (window.size) |s| {
        try w.print(arena, "  size       {d}x{d}  (client)\n", .{ s.width, s.height });
    }

    if (window.min_size) |s| try w.print(arena, "  min        {d}x{d}\n", .{ s.width, s.height });
    if (window.max_size) |s| try w.print(arena, "  max        {d}x{d}\n", .{ s.width, s.height });

    if (window.pid) |pid| try w.print(arena, "  pid        {d}\n", .{pid});
    if (window.parent) |parent| try w.print(arena, "  parent     {s}\n", .{parent});
    if (window.decoration) |d| try w.print(arena, "  decoration {s}\n", .{d});
    if (window.captured) |n| {
        if (n > 0) try w.print(arena, "  captured   {d} session(s)\n", .{n});
    }

    var flags: std.ArrayList(u8) = .empty;
    inline for (.{
        .{ window.focused, "focused" },
        .{ window.float, "float" },
        .{ window.fullscreen, "fullscreen" },
        .{ window.dialog, "dialog" },
        .{ window.hidden, "hidden" },
        .{ window.scratchpad, "scratchpad" },
    }) |flag| {
        if (flag[0]) try flags.print(arena, " {s}", .{flag[1]});
    }
    if (window.presentation) |p| {
        if (!std.mem.eql(u8, p, "vsync")) try flags.print(arena, " {s}", .{p});
    }
    if (flags.items.len > 0) try w.print(arena, "  flags     {s}\n", .{flags.items});
}

/// Write everything, retrying short writes.
fn write(fd: posix.fd_t, bytes: []const u8) !void {
    var sent: usize = 0;

    while (sent < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + sent, bytes.len - sent);

        if (syscall.failed(rc)) {
            return switch (syscall.errno(rc)) {
                @backingInt(linux.E.INTR) => continue,
                @backingInt(linux.E.PIPE) => std.process.exit(0),
                else => error.WriteFailed,
            };
        }

        sent += rc;
    }
}

test "the line reader splits chunks into lines and keeps partial ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fds: [2]i32 = undefined;
    try std.testing.expect(!syscall.failed(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = std.c.close(fds[0]);

    var reader: LineReader = .{ .fd = fds[0] };

    // Two lines and the start of a third in one read.
    try write(fds[1], "{\"ok\"}\n{\"a\":1}\n{\"b\"");
    try std.testing.expectEqualStrings("{\"ok\"}", (try reader.next(arena)).?);
    try std.testing.expectEqualStrings("{\"a\":1}", (try reader.next(arena)).?);

    try write(fds[1], ":2}\n");
    try std.testing.expectEqualStrings("{\"b\":2}", (try reader.next(arena)).?);

    // A line longer than one chunk.
    const long = try arena.alloc(u8, LineReader.chunk * 2 + 10);
    @memset(long, 'x');
    var writer = std.Thread.spawn(.{}, struct {
        fn run(fd: i32, bytes: []const u8) void {
            write(fd, bytes) catch {};
            write(fd, "\n") catch {};
            _ = std.c.close(fd);
        }
    }.run, .{ fds[1], long }) catch return error.SkipZigTest;
    try std.testing.expectEqual(long.len, (try reader.next(arena)).?.len);
    writer.join();

    try std.testing.expectEqual(@as(?[]const u8, null), try reader.next(arena));
}

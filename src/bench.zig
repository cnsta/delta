const std = @import("std");

const wm = &@import("Delta.zig").instance;
const geom = @import("util/geom.zig");
const protocol = @import("ipc/protocol.zig");
const Publisher = @import("ipc/Publisher.zig");
const rules = @import("layouts/rules.zig");

const Config = @import("Config.zig");
const Dwindle = @import("layouts/Dwindle.zig");
const Stats = @import("util/stats.zig");
const Window = @import("Window.zig");

const sizes = [_]usize{ 4, 16, 64, 256 };
const max_windows = 256;
const regress_ratio = 1.25;

const budget_ns = 150 * std.time.ns_per_ms;
const max_samples = 2000;
const min_samples = 5;

const area: geom.Rect = .{ .x = 0, .y = 0, .width = 2560, .height = 1440 };

pub const Result = struct {
    name: []const u8,
    n: usize,
    median_ns: f64,
    p90_ns: f64,
    allocs: f64,
    samples: usize,
};

const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    quick: bool = false,
    config_path: ?[]const u8 = null,

    windows: [max_windows]Window = undefined,
    results: std.ArrayList(Result) = .empty,

    fn freshWindows(b: *Bench, n: usize) []Window {
        const ws = b.windows[0..n];
        for (ws) |*w| {
            w.* = undefined;
            w.tile = .none;
            w.slot = geom.Rect.zero;
            w.float = true;
            w.limits = .{};
            w.ruled = .{};
        }
        return ws;
    }

    fn dwindle(b: *Bench, layout: *Dwindle, n: usize) void {
        layout.* = .{ .area = area };
        const ws = b.freshWindows(n);
        for (ws, 0..) |*w, i| layout.insert(w, if (i == 0) null else &ws[i - 1], null);
    }

    fn clear(layout: *Dwindle, ws: []Window) void {
        for (ws) |*w| layout.remove(w);
    }

    fn measure(b: *Bench, name: []const u8, n: usize, ops: usize, op: anytype) !void {
        var samples: std.ArrayList(u64) = try .initCapacity(b.gpa, max_samples);
        defer samples.deinit(b.gpa);

        var context = op;
        if (!b.quick) context.run();

        const allocs_before = Stats.counting.allocs;
        const start = Stats.now(b.io);
        while (true) {
            const t0 = Stats.now(b.io);
            context.run();
            samples.appendAssumeCapacity(Stats.now(b.io) - t0);

            if (b.quick) break;
            const spent = Stats.now(b.io) - start;
            if (samples.items.len >= max_samples) break;
            if (samples.items.len >= min_samples and spent >= budget_ns) break;
        }
        const allocs = Stats.counting.allocs - allocs_before;

        std.mem.sortUnstable(u64, samples.items, {}, std.sort.asc(u64));
        const count = samples.items.len;
        const per_op = @as(f64, @floatFromInt(ops));

        try b.results.append(b.gpa, .{
            .name = name,
            .n = n,
            .median_ns = @as(f64, @floatFromInt(samples.items[count / 2])) / per_op,
            .p90_ns = @as(f64, @floatFromInt(samples.items[(count * 9) / 10])) / per_op,
            .allocs = @as(f64, @floatFromInt(allocs)) / (per_op * @as(f64, @floatFromInt(count))),
            .samples = count,
        });
    }

    fn runAll(b: *Bench) !void {
        for (sizes) |n| {
            if (b.quick and n > 4) break;
            try b.dwindleCases(n);
            try b.jsonCases(n);
        }
        try b.placeCase();
        if (b.config_path) |path| try b.configCase(path);
    }

    fn dwindleCases(b: *Bench, n: usize) !void {
        try b.measure("dwindle.build+clear", n, n, struct {
            b: *Bench,
            n: usize,
            fn run(c: @This()) void {
                var layout: Dwindle = undefined;
                c.b.dwindle(&layout, c.n);
                clear(&layout, c.b.windows[0..c.n]);
            }
        }{ .b = b, .n = n });

        var layout: Dwindle = undefined;
        b.dwindle(&layout, n);
        defer clear(&layout, b.windows[0..n]);
        const ws = b.windows[0..n];

        try b.measure("dwindle.arrange", n, 1, struct {
            layout: *Dwindle,
            fn run(c: @This()) void {
                c.layout.arrange(area, .{});
            }
        }{ .layout = &layout });

        try b.measure("dwindle.contains_all", n, 1, struct {
            layout: *Dwindle,
            ws: []Window,
            fn run(c: @This()) void {
                var hits: usize = 0;
                for (c.ws) |*w| hits += @intFromBool(c.layout.contains(w));
                std.mem.doNotOptimizeAway(hits);
            }
        }{ .layout = &layout, .ws = ws });

        try b.measure("dwindle.leafRect_deepest", n, 64, struct {
            layout: *Dwindle,
            w: *Window,
            fn run(c: @This()) void {
                for (0..64) |_| std.mem.doNotOptimizeAway(c.layout.leafRect(c.w));
            }
        }{ .layout = &layout, .w = &ws[n - 1] });

        try b.measure("dwindle.tileAt", n, 256, struct {
            layout: *Dwindle,
            fn run(c: @This()) void {
                var prng: std.Random.DefaultPrng = .init(0xde17a);
                const r = prng.random();
                for (0..256) |_| {
                    const p: geom.Point = .{
                        .x = r.intRangeLessThan(i32, 0, area.width),
                        .y = r.intRangeLessThan(i32, 0, area.height),
                    };
                    std.mem.doNotOptimizeAway(c.layout.tileAt(p));
                }
            }
        }{ .layout = &layout });

        try b.measure("dwindle.dropLanding", n, n, struct {
            layout: *Dwindle,
            ws: []Window,
            fn run(c: @This()) void {
                const zone: Dwindle.Zone = .{ .split = .vertical, .before = true };
                for (c.ws, 0..) |*w, i| {
                    const target = &c.ws[(i + c.ws.len / 2) % c.ws.len];
                    std.mem.doNotOptimizeAway(c.layout.dropLanding(w, target, zone));
                }
            }
        }{ .layout = &layout, .ws = ws });
    }

    fn placeCase(b: *Bench) !void {
        try b.measure("rules.placeWith", 1, 256, struct {
            fn run(_: @This()) void {
                var box: geom.Rect = .{ .x = 0, .y = 0, .width = 1280, .height = 1440 };
                for (0..256) |i| {
                    box.width = 600 + @as(i32, @intCast(i));
                    std.mem.doNotOptimizeAway(rules.placeWith(box, area, .{}, .{}, true));
                }
            }
        }{});
    }

    fn configCase(b: *Bench, path: []const u8) !void {
        try b.measure("config.load", 1, 1, struct {
            b: *Bench,
            path: []const u8,
            fn run(c: @This()) void {
                var report: ?[]const u8 = null;
                const loaded = Config.load(c.b.gpa, c.b.io, c.path, &report) catch null;
                if (report) |r| {
                    std.log.err("config.load: {s}", .{r});
                    c.b.gpa.free(r);
                }
                if (loaded) |l| {
                    var arena = l.arena;
                    arena.deinit();
                }
            }
        }{ .b = b, .path = path });
    }

    fn jsonCases(b: *Bench, n: usize) !void {
        var arena_state = std.heap.ArenaAllocator.init(b.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const lean = try arena.alloc(protocol.Window, n);
        const rich = try arena.alloc(protocol.WindowInfo, n);
        for (lean, rich, 0..) |*l, *r, i| {
            const id = try std.fmt.allocPrint(arena, "{d}", .{1000 + i});
            l.* = .{
                .id = id,
                .app_id = "foot",
                .title = "~/.repositories/claude_staging/delta: nvim src/Delta.zig",
                .workspace = @intCast(i % 9 + 1),
                .focused = i == 0,
                .float = false,
                .fullscreen = false,
            };
            r.* = .{
                .id = id,
                .app_id = l.app_id,
                .title = l.title,
                .workspace = l.workspace,
                .focused = l.focused,
                .float = false,
                .fullscreen = false,
                .output = "DP-3",
                .pid = 4242,
                .geometry = .{ .x = 10, .y = 10, .width = 1260, .height = 700 },
                .size = .{ .width = 1260, .height = 700 },
                .decoration = "ssd",
            };
        }

        try b.measure("json.windows_changed", n, 1, struct {
            gpa: std.mem.Allocator,
            lean: []const protocol.Window,
            fn run(c: @This()) void {
                const line = std.json.Stringify.valueAlloc(c.gpa, protocol.Event{ .windows_changed = c.lean }, .{}) catch return;
                c.gpa.free(line);
            }
        }{ .gpa = b.gpa, .lean = lean });

        // An unchanged windows_changed now costs a hash, not the JSON above.
        var publisher: Publisher = .{};
        var primed: std.ArrayList(u8) = .empty;
        defer primed.deinit(b.gpa);
        _ = try publisher.add(b.gpa, &primed, .windows, lean);

        try b.measure("hash.windows_unchanged", n, 1, struct {
            gpa: std.mem.Allocator,
            publisher: *Publisher,
            out: *std.ArrayList(u8),
            lean: []const protocol.Window,
            fn run(c: @This()) void {
                std.mem.doNotOptimizeAway(c.publisher.add(c.gpa, c.out, .windows, c.lean) catch true);
            }
        }{ .gpa = b.gpa, .publisher = &publisher, .out = &primed, .lean = lean });

        try b.measure("json.windows_reply", n, 1, struct {
            gpa: std.mem.Allocator,
            rich: []const protocol.WindowInfo,
            fn run(c: @This()) void {
                const line = std.json.Stringify.valueAlloc(c.gpa, protocol.Reply{ .windows = c.rich }, .{}) catch return;
                c.gpa.free(line);
            }
        }{ .gpa = b.gpa, .rich = rich });
    }
};

pub fn main(init: std.process.Init) !void {
    Stats.counting = .{ .child = std.heap.smp_allocator };
    const gpa = Stats.counting.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);

    var json_path: ?[]const u8 = null;
    var compare_path: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else null;
        if (std.mem.eql(u8, arg, "--json") and value != null) {
            json_path = value;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--compare") and value != null) {
            compare_path = value;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--config") and value != null) {
            config_path = value;
            i += 1;
        } else {
            std.debug.print("usage: bench [--json FILE] [--compare FILE] [--config FILE]\n", .{});
            std.process.exit(2);
        }
    }

    wm.config = .{};
    wm.gpa = gpa;

    var bench: Bench = .{ .gpa = gpa, .io = init.io, .config_path = config_path };
    defer bench.results.deinit(gpa);
    try bench.runAll();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try table(gpa, &out, bench.results.items);

    var failed = false;
    if (compare_path) |path| failed = try compare(gpa, init.io, &out, path, bench.results.items);

    std.debug.print("{s}", .{out.items});

    if (json_path) |path| {
        const text = try std.json.Stringify.valueAlloc(gpa, .{ .cases = bench.results.items }, .{ .whitespace = .indent_2 });
        defer gpa.free(text);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = text });
        std.debug.print("wrote {s}\n", .{path});
    }

    if (failed) std.process.exit(1);
}

fn table(gpa: std.mem.Allocator, out: *std.ArrayList(u8), results: []const Result) !void {
    try out.print(gpa, "{s:<24} {s:>5} {s:>12} {s:>12} {s:>8} {s:>7}\n", .{ "case", "n", "median ns", "p90 ns", "allocs", "samples" });
    for (results) |r| {
        try out.print(gpa, "{s:<24} {d:>5} {d:>12.1} {d:>12.1} {d:>8.2} {d:>7}\n", .{ r.name, r.n, r.median_ns, r.p90_ns, r.allocs, r.samples });
    }
}

fn compare(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.ArrayList(u8),
    path: []const u8,
    results: []const Result,
) !bool {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 22));
    defer gpa.free(text);

    const Baseline = struct { cases: []const Result };
    const parsed = try std.json.parseFromSlice(Baseline, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    var failed = false;
    try out.print(gpa, "\ncompared with {s} (flag > {d:.2}×):\n", .{ path, regress_ratio });
    for (results) |r| {
        const base = for (parsed.value.cases) |c| {
            if (c.n == r.n and std.mem.eql(u8, c.name, r.name)) break c;
        } else continue;

        const ratio = r.median_ns / @max(base.median_ns, 0.001);
        const slow = ratio > regress_ratio;
        if (slow) failed = true;
        try out.print(gpa, "{s:<24} {d:>5} {d:>7.2}×{s}\n", .{ r.name, r.n, ratio, if (slow) "  REGRESSED" else "" });
    }
    return failed;
}

test "every bench case runs" {
    wm.config = .{};
    wm.gpa = std.testing.allocator;

    var bench: Bench = .{ .gpa = std.testing.allocator, .io = std.testing.io, .quick = true };
    defer bench.results.deinit(std.testing.allocator);
    try bench.runAll();

    try std.testing.expect(bench.results.items.len > 0);
    for (bench.results.items) |r| try std.testing.expect(r.samples == 1);
}

const std = @import("std");

const protocol = @import("protocol.zig");

const Publisher = @This();

pub const Kind = enum { outputs, workspaces, windows };

hashes: std.EnumArray(Kind, ?u64) = .initFill(null),

pub fn reset(p: *Publisher) void {
    p.hashes = .initFill(null);
}

pub fn add(
    p: *Publisher,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    comptime kind: Kind,
    payload: anytype,
) error{OutOfMemory}!bool {
    const hash = digest(payload);
    const last = p.hashes.getPtr(kind);
    if (last.* == hash) return false;

    const event = @unionInit(protocol.Event, @tagName(kind) ++ "_changed", payload);

    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, out);
    defer out.* = aw.toArrayList();
    std.json.Stringify.value(event, .{}, &aw.writer) catch return error.OutOfMemory;
    aw.writer.writeByte('\n') catch return error.OutOfMemory;

    last.* = hash;
    return true;
}

fn digest(payload: anytype) u64 {
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHashStrat(&h, payload, .DeepRecursive);
    return h.final();
}

fn testWindows(title: []const u8) [2]protocol.Window {
    return .{
        .{ .id = "a", .app_id = "foot", .title = title, .workspace = 1, .focused = true, .float = false, .fullscreen = false },
        .{ .id = "b", .app_id = null, .title = null, .workspace = 2, .focused = false, .float = true, .fullscreen = false },
    };
}

const test_workspaces = [_]protocol.Workspace{
    .{ .id = 1, .output = "DP-1", .active = true, .focused = true, .populated = true },
};

test "an unchanged payload sends nothing, a changed one only its own event" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var p: Publisher = .{};

    const first = testWindows("one");
    try std.testing.expect(try p.add(gpa, &out, .windows, @as([]const protocol.Window, &first)));
    try std.testing.expect(try p.add(gpa, &out, .workspaces, @as([]const protocol.Workspace, &test_workspaces)));

    out.clearRetainingCapacity();
    try std.testing.expect(!try p.add(gpa, &out, .windows, @as([]const protocol.Window, &first)));
    try std.testing.expect(!try p.add(gpa, &out, .workspaces, @as([]const protocol.Workspace, &test_workspaces)));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    const renamed = testWindows("two");
    try std.testing.expect(try p.add(gpa, &out, .windows, @as([]const protocol.Window, &renamed)));
    try std.testing.expect(!try p.add(gpa, &out, .workspaces, @as([]const protocol.Workspace, &test_workspaces)));
    try std.testing.expect(std.mem.startsWith(u8, out.items, "{\"windows_changed\":["));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\n"));
}

test "a title rewritten at the same address is a change" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var p: Publisher = .{};

    var buf = "title 1".*;
    const windows = testWindows(&buf);
    try std.testing.expect(try p.add(gpa, &out, .windows, @as([]const protocol.Window, &windows)));

    buf[6] = '2';
    try std.testing.expect(try p.add(gpa, &out, .windows, @as([]const protocol.Window, &windows)));
}

test "reset sends every kind again" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var p: Publisher = .{};

    const windows = testWindows("x");
    _ = try p.add(gpa, &out, .windows, @as([]const protocol.Window, &windows));
    p.reset();
    try std.testing.expect(try p.add(gpa, &out, .windows, @as([]const protocol.Window, &windows)));
}

test "an event line is byte-identical to stringifying the event" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var p: Publisher = .{};

    const windows = testWindows("~/src: nvim \"quoted\"");
    const slice: []const protocol.Window = &windows;
    _ = try p.add(gpa, &out, .windows, slice);

    const expected = try std.json.Stringify.valueAlloc(gpa, protocol.Event{ .windows_changed = slice }, .{});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.items[0 .. out.items.len - 1]);
    try std.testing.expectEqual(@as(u8, '\n'), out.items[out.items.len - 1]);
}

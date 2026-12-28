const std = @import("std");

const Allocator = std.mem.Allocator;

/// Longer than any title anyone reads.
const max_len = 1024;

/// What a client calls itself, made safe to match.
fn clean(buf: *[max_len]u8, raw: []const u8) []const u8 {
    if (raw.len <= max_len) {
        for (raw) |byte| {
            if (byte < 0x20 or byte > 0x7e) break;
        } else return raw;
    }

    var len: usize = 0;
    var rest = raw;
    while (rest.len > 0) {
        const n, const char = next(rest);
        rest = rest[n..];
        if (len + char.len > max_len) break;
        @memcpy(buf[len..][0..char.len], char);
        len += char.len;
    }
    return buf[0..len];
}

/// How many bytes to skip, and what to put in their place.
fn next(raw: []const u8) struct { usize, []const u8 } {
    const broken = "\u{fffd}";
    const n = std.unicode.utf8ByteSequenceLength(raw[0]) catch return .{ 1, broken };
    if (n > raw.len) return .{ 1, broken };
    const c = std.unicode.utf8Decode(raw[0..n]) catch return .{ 1, broken };
    return switch (c) {
        0...0x1f, 0x7f...0x9f => .{ n, " " },
        else => .{ n, raw[0..n] },
    };
}

/// Keeps a cleaned copy of `incoming`. True if that changed anything.
pub fn replace(gpa: Allocator, owned: *?[]const u8, incoming: ?[*:0]const u8) Allocator.Error!bool {
    var buf: [max_len]u8 = undefined;
    const new: ?[]const u8 = if (incoming) |ptr| clean(&buf, std.mem.sliceTo(ptr, 0)) else null;

    if (owned.*) |current| {
        if (new) |value| {
            if (std.mem.eql(u8, current, value)) return false;
        }
    } else if (new == null) {
        return false;
    }

    const duped: ?[]const u8 = if (new) |value| try gpa.dupe(u8, value) else null;

    if (owned.*) |current| gpa.free(current);
    owned.* = duped;
    return true;
}

pub fn free(gpa: Allocator, owned: *?[]const u8) void {
    if (owned.*) |current| gpa.free(current);
    owned.* = null;
}

test "replace reports only real changes" {
    const gpa = std.testing.allocator;
    var owned: ?[]const u8 = null;
    defer free(gpa, &owned);

    try std.testing.expect(try replace(gpa, &owned, "firefox"));
    try std.testing.expectEqualStrings("firefox", owned.?);

    try std.testing.expect(!try replace(gpa, &owned, "firefox"));

    try std.testing.expect(try replace(gpa, &owned, "alacritty"));
    try std.testing.expectEqualStrings("alacritty", owned.?);

    try std.testing.expect(try replace(gpa, &owned, null));
    try std.testing.expect(owned == null);

    try std.testing.expect(!try replace(gpa, &owned, null));
}

test "replace does not leak across many updates" {
    const gpa = std.testing.allocator;
    var owned: ?[]const u8 = null;
    defer free(gpa, &owned);

    var buf: [32]u8 = undefined;
    for (0..100) |i| {
        const title = try std.fmt.bufPrintSentinel(&buf, "page {d} - browser", .{i}, 0);
        try std.testing.expect(try replace(gpa, &owned, title.ptr));
    }
}

test "clean: valid text passes, the rest is replaced" {
    var buf: [max_len]u8 = undefined;
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "~/src/delta", "~/src/delta" },
        .{ "caf\u{e9} \u{1f511}", "caf\u{e9} \u{1f511}" },
        .{ "caf\xe9", "caf\u{fffd}" },
        .{ "cut \xf0\x9f\x94", "cut \u{fffd}\u{fffd}\u{fffd}" },
        .{ "\xc0\x80\xed\xa0\x80", "\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
        .{ "a\x1b[31mb\x07\nc\x7f", "a [31mb  c " },
        .{ "csi \u{9b}31m", "csi  31m" },
    }) |case| try std.testing.expectEqualStrings(case[1], clean(&buf, case[0]));
}

test "clean: cuts a long title between characters" {
    var buf: [max_len]u8 = undefined;
    const ascii: [max_len + 1]u8 = @splat('x');
    try std.testing.expectEqual(max_len, clean(&buf, &ascii).len);

    const wide = "\u{20ac}";
    var long: [max_len * 2]u8 = undefined;
    for (&long, 0..) |*byte, i| byte.* = wide[i % wide.len];
    const cut = clean(&buf, &long);
    try std.testing.expect(cut.len <= max_len and cut.len > max_len - wide.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

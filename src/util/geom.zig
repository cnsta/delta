const std = @import("std");

/// Larger than any screen, and small enough to add up without overflow.
pub const max_extent = 1 << 15;

/// A size that a client chose.
pub fn clampExtent(value: i32) i32 {
    return std.math.clamp(value, 0, max_extent);
}

pub const Point = struct {
    x: i32,
    y: i32,

    pub const zero: Point = .{ .x = 0, .y = 0 };

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn eql(a: Point, b: Point) bool {
        return a.x == b.x and a.y == b.y;
    }
};

pub const Size = struct {
    width: i32,
    height: i32,

    pub const zero: Size = .{ .width = 0, .height = 0 };

    pub fn eql(a: Size, b: Size) bool {
        return a.width == b.width and a.height == b.height;
    }
};

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub const zero: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

    pub fn origin(r: Rect) Point {
        return .{ .x = r.x, .y = r.y };
    }

    pub fn size(r: Rect) Size {
        return .{ .width = r.width, .height = r.height };
    }

    pub fn contains(r: Rect, p: Point) bool {
        return p.x >= r.x and p.x < r.x + r.width and
            p.y >= r.y and p.y < r.y + r.height;
    }

    pub fn center(r: Rect) Point {
        return .{
            .x = r.x + @divTrunc(r.width, 2),
            .y = r.y + @divTrunc(r.height, 2),
        };
    }

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and
            a.width == b.width and a.height == b.height;
    }

    pub fn translate(r: Rect, dx: i32, dy: i32) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .width = r.width, .height = r.height };
    }

    pub fn outset(r: Rect, by: i32) Rect {
        return .{ .x = r.x - by, .y = r.y - by, .width = r.width + 2 * by, .height = r.height + 2 * by };
    }

    pub fn intersects(a: Rect, b: Rect) bool {
        if (a.width <= 0 or a.height <= 0 or b.width <= 0 or b.height <= 0) return false;
        return a.x < b.x + b.width and b.x < a.x + a.width and
            a.y < b.y + b.height and b.y < a.y + a.height;
    }
};

pub const Direction = enum {
    left,
    right,
    up,
    down,

    pub fn delta(dir: Direction, step: i32) Point {
        return switch (dir) {
            .left => .{ .x = -step, .y = 0 },
            .right => .{ .x = step, .y = 0 },
            .up => .{ .x = 0, .y = -step },
            .down => .{ .x = 0, .y = step },
        };
    }
};

pub const Edges = struct {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,

    pub fn blocks(edges: Edges, dir: Direction) bool {
        return switch (dir) {
            .left => edges.left,
            .right => edges.right,
            .up => edges.top,
            .down => edges.bottom,
        };
    }
};

test "Rect.intersects needs a shared pixel" {
    const a: Rect = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
    try std.testing.expect(a.intersects(.{ .x = 99, .y = 99, .width = 10, .height = 10 }));
    try std.testing.expect(!a.intersects(.{ .x = 100, .y = 0, .width = 10, .height = 10 }));
    try std.testing.expect(!a.intersects(.{ .x = 0, .y = -10, .width = 10, .height = 10 }));
    try std.testing.expect(!a.intersects(.{ .x = 10, .y = 10, .width = 0, .height = 10 }));
    try std.testing.expect(a.intersects(.{ .x = -50, .y = -50, .width = 500, .height = 500 }));
}

test "Rect.contains is half-open" {
    const left: Rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    const right: Rect = .{ .x = 10, .y = 0, .width = 10, .height = 10 };

    const on_edge: Point = .{ .x = 10, .y = 5 };
    try std.testing.expect(!left.contains(on_edge));
    try std.testing.expect(right.contains(on_edge));

    try std.testing.expect(left.contains(.{ .x = 0, .y = 0 }));
    try std.testing.expect(!left.contains(.{ .x = 9, .y = 10 }));
}

test "Rect.center rounds toward the origin" {
    const odd: Rect = .{ .x = 0, .y = 0, .width = 5, .height = 5 };
    try std.testing.expect(odd.center().eql(.{ .x = 2, .y = 2 }));

    const negative: Rect = .{ .x = -10, .y = -10, .width = 5, .height = 5 };
    try std.testing.expect(negative.center().eql(.{ .x = -8, .y = -8 }));
}

test "Rect.outset grows every side" {
    const r: Rect = .{ .x = 10, .y = 20, .width = 30, .height = 40 };
    try std.testing.expect(r.outset(3).eql(.{ .x = 7, .y = 17, .width = 36, .height = 46 }));
    try std.testing.expect(r.outset(0).eql(r));
}

const std = @import("std");

const geom = @import("../util/geom.zig");
const wm = &@import("../Delta.zig").instance;

const Config = @import("../Config.zig");
const Output = @import("../Output.zig");

pub fn between() i32 {
    return wm.config.gaps.between;
}

fn edge() i32 {
    return wm.config.gaps.edge;
}

pub fn borderWidth() i32 {
    return wm.config.border.width;
}

pub fn resizeStep() i32 {
    return wm.config.layout.resize_step;
}

pub const Limits = struct {
    min: geom.Size = geom.Size.zero,
    max: geom.Size = geom.Size.zero,
};

pub const Edges = struct {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,

    pub fn eql(a: Edges, b: Edges) bool {
        return a.top == b.top and a.bottom == b.bottom and
            a.left == b.left and a.right == b.right;
    }
};

pub const all_edges: Edges = .{ .top = true, .bottom = true, .left = true, .right = true };

pub const Placement = struct {
    content: geom.Rect,
    tiled: Edges,
    borders: Edges = all_edges,
};

/// The usable area inset by each side's outer gap.
pub fn workArea(output: *const Output) geom.Rect {
    const usable = output.usableArea();
    const bar = output.blockedEdges();
    const left = outerGap(bar.left);
    const top = outerGap(bar.top);
    const right = outerGap(bar.right);
    const bottom = outerGap(bar.bottom);

    return .{
        .x = usable.x - output.x + left,
        .y = usable.y - output.y + top,
        .width = @max(1, usable.width - left - right),
        .height = @max(1, usable.height - top - bottom),
    };
}

/// Gap between the tiles and an output edge: `gaps.bar` (else `edge`) where
/// an exclusive layer (a bar) sits. With `.between` borders a bare edge has no
/// border, so no gap either.
pub fn outerGap(bar: bool) i32 {
    if (bar) return wm.config.gaps.bar orelse edge();
    return switch (wm.config.border.style) {
        .all => edge(),
        .between => 0,
    };
}

/// Edges of a tile that get a border: all, or with `.between` only those
/// facing another tile (`tiled`) or a bar.
pub fn tileBorders(tiled: Edges, bar: geom.Edges) Edges {
    return switch (wm.config.border.style) {
        .all => all_edges,
        .between => .{
            .top = tiled.top or bar.top,
            .bottom = tiled.bottom or bar.bottom,
            .left = tiled.left or bar.left,
            .right = tiled.right or bar.right,
        },
    };
}

pub fn place(box: geom.Rect, area: geom.Rect, limits: Limits, bar: geom.Edges) Placement {
    return placeWith(box, area, limits, bar, true);
}

/// `bordered = false` (a `.border = false` rule): no border on any side, and
/// no inset for one.
pub fn placeWith(box: geom.Rect, area: geom.Rect, limits: Limits, bar: geom.Edges, bordered: bool) Placement {
    const half = @divExact(between(), 2);
    const border = borderWidth();

    const tiled: Edges = .{
        .left = !sticks(box.x, area.x),
        .top = !sticks(box.y, area.y),
        .right = !sticks(box.x + box.width, area.x + area.width),
        .bottom = !sticks(box.y + box.height, area.y + area.height),
    };

    const borders: Edges = if (bordered) tileBorders(tiled, bar) else .{};

    const left = inset(borders.left, border) + inset(tiled.left, half);
    const top = inset(borders.top, border) + inset(tiled.top, half);
    const right = inset(borders.right, border) + inset(tiled.right, half);
    const bottom = inset(borders.bottom, border) + inset(tiled.bottom, half);

    var content: geom.Rect = .{
        .x = box.x + left,
        .y = box.y + top,
        .width = @max(1, box.width - left - right),
        .height = @max(1, box.height - top - bottom),
    };

    clamp(&content, limits, area);

    return .{ .content = content, .tiled = tiled, .borders = borders };
}

fn inset(on: bool, amount: i32) i32 {
    return if (on) amount else 0;
}

pub fn placeFloat(box: geom.Rect, area: geom.Rect, limits: Limits) Placement {
    var content = box;

    if (limits.min.width > 0) content.width = @max(content.width, limits.min.width);
    if (limits.max.width > 0) content.width = @min(content.width, limits.max.width);
    if (limits.min.height > 0) content.height = @max(content.height, limits.min.height);
    if (limits.max.height > 0) content.height = @min(content.height, limits.max.height);

    keepReachable(&content, area);

    return .{ .content = content, .tiled = .{} };
}

pub fn resizeEdges(box: geom.Rect, pointer: geom.Point) Edges {
    const middle = box.center();
    const left = pointer.x < middle.x;
    const top = pointer.y < middle.y;
    return .{ .left = left, .right = !left, .top = top, .bottom = !top };
}

pub fn resizeBox(start: geom.Rect, dx: i32, dy: i32, edges: Edges, limits: Limits) geom.Rect {
    var box = start;

    if (edges.left) box.width -= dx else if (edges.right) box.width += dx;
    if (edges.top) box.height -= dy else if (edges.bottom) box.height += dy;

    box.width = limit(box.width, limits.min.width, limits.max.width);
    box.height = limit(box.height, limits.min.height, limits.max.height);

    if (edges.left) box.x = start.x + start.width - box.width;
    if (edges.top) box.y = start.y + start.height - box.height;

    return box;
}

fn limit(extent: i32, min: i32, max: i32) i32 {
    var result = extent;
    if (min > 0) result = @max(result, min);
    if (max > 0) result = @min(result, max);
    return @max(1, result);
}

const max_overshoot = 64;

pub fn overshoot(slot: geom.Size, got: geom.Size, current: geom.Size) ?geom.Size {
    const width = slot.width - got.width;
    const height = slot.height - got.height;
    if (width > max_overshoot or height > max_overshoot) return null;

    return .{
        .width = overshootBy(width, current.width),
        .height = overshootBy(height, current.height),
    };
}

fn overshootBy(missing: i32, current: i32) i32 {
    if (missing <= 0) return current;
    return @min(max_overshoot, @max(current * 2, missing));
}

fn keepReachable(content: *geom.Rect, area: geom.Rect) void {
    const border = borderWidth();
    const show_x = std.math.clamp(@divTrunc(content.width, 4), 10, 75) + border;
    const show_y = std.math.clamp(@divTrunc(content.height, 4), 10, 75) + border;

    // An area too small for both keeps the right and bottom edges in reach.
    const low_x = area.x + show_x - content.width;
    const low_y = area.y + show_y - content.height;
    content.x = std.math.clamp(content.x, low_x, @max(low_x, area.x + area.width - show_x));
    content.y = std.math.clamp(content.y, low_y, @max(low_y, area.y + area.height - show_y));
}

fn clamp(content: *geom.Rect, limits: Limits, area: geom.Rect) void {
    var width = content.width;
    var height = content.height;

    if (limits.min.width > 0) width = @max(width, limits.min.width);
    if (limits.max.width > 0) width = @min(width, limits.max.width);
    if (limits.min.height > 0) height = @max(height, limits.min.height);
    if (limits.max.height > 0) height = @min(height, limits.max.height);

    if (width == content.width and height == content.height) return;

    content.x += @divTrunc(content.width - width, 2);
    content.y += @divTrunc(content.height - height, 2);
    content.width = width;
    content.height = height;

    content.x = std.math.clamp(content.x, area.x, @max(area.x, area.x + area.width - width));
    content.y = std.math.clamp(content.y, area.y, @max(area.y, area.y + area.height - height));
}

fn sticks(a: i32, b: i32) bool {
    return @abs(a - b) <= 1;
}

pub fn showDesktopDirection(
    is_float: bool,
    escape: ?geom.Direction,
    box: geom.Rect,
    output: *const Output,
    blocked: geom.Edges,
) geom.Direction {
    const primary = if (is_float) floatDirection(box, output, blocked) else escape;
    return primary orelse fallbackDirection(blocked);
}

fn floatDirection(box: geom.Rect, output: *const Output, blocked: geom.Edges) ?geom.Direction {
    if (box.width == 0 or box.height == 0) return null;

    const c = output.rect().center();
    const wc = box.center();
    const dx = wc.x - c.x;
    const dy = wc.y - c.y;

    const primary: geom.Direction = if (@abs(dx) >= @abs(dy))
        (if (dx >= 0) .right else .left)
    else
        (if (dy >= 0) .down else .up);
    if (!blocked.blocks(primary)) return primary;

    const secondary: geom.Direction = if (primary == .left or primary == .right)
        (if (dy >= 0) .down else .up)
    else
        (if (dx >= 0) .right else .left);
    if (!blocked.blocks(secondary)) return secondary;

    return null;
}

fn fallbackDirection(blocked: geom.Edges) geom.Direction {
    if (blocked.top) return .down;
    if (blocked.bottom) return .up;
    if (blocked.left) return .right;
    if (blocked.right) return .left;
    return .down;
}

/// Where a window sits relative to the scratchpad.
pub const ScratchPlace = enum {
    /// In the scratchpad itself.
    inside,
    /// On the workspace the open scratchpad is drawn over.
    covered,
    elsewhere,
};

/// Whether a window slides off screen for the scratchpad: its own windows
/// while it is closed, the covered workspace's while it is open, and any
/// window waiting to finish a move (it slides out first).
pub fn scratchHidden(open: bool, where: ScratchPlace, moving: bool) bool {
    if (moving) return true;
    return switch (where) {
        .inside => !open,
        .covered => open,
        .elsewhere => false,
    };
}

/// How far `b` lies from `a` going `dir`, and how much they share across
/// it; null if `b` is not that way or doesn't overlap across it.
pub const Reach = struct { gap: i32, overlap: i32 };

pub fn reach(a: geom.Rect, b: geom.Rect, dir: geom.Direction) ?Reach {
    const overlap = switch (dir) {
        .left, .right => @min(a.y + a.height, b.y + b.height) - @max(a.y, b.y),
        .up, .down => @min(a.x + a.width, b.x + b.width) - @max(a.x, b.x),
    };
    if (overlap <= 0) return null;

    const gap = switch (dir) {
        .left => if (b.x + b.width <= a.x) a.x - (b.x + b.width) else return null,
        .right => if (b.x >= a.x + a.width) b.x - (a.x + a.width) else return null,
        .up => if (b.y + b.height <= a.y) a.y - (b.y + b.height) else return null,
        .down => if (b.y >= a.y + a.height) b.y - (a.y + a.height) else return null,
    };
    return .{ .gap = gap, .overlap = overlap };
}

pub const Directional = struct { reach: Reach, serial: u64 };

/// Directional focus: of the windows about as near as the nearest (within
/// `slack`, so a column split three ways counts as one wall), the most
/// recently focused wins, then the one sharing the most edge. Going right
/// and back left thus returns to the window you came from.
pub fn preferDirectional(cand: Directional, best: ?Directional, nearest: i32, slack: i32) bool {
    if (cand.reach.gap > nearest + slack) return false;
    const b = best orelse return true;
    if (cand.serial != b.serial) return cand.serial > b.serial;
    return cand.reach.overlap > b.reach.overlap;
}

/// A rule's `.size`/`.position` over a float's natural box. Each value is a
/// fraction when <= 1 (of the work area for sizes; of the free space for
/// positions, so 0 = left/top, 0.5 = centered, 1 = right/bottom) and pixels
/// above that (positions from the work area's left/top). Without a position
/// a resized box stays centered where it was.
pub fn ruleBox(area: geom.Rect, natural: geom.Rect, size: ?Config.RuleSize, position: ?Config.RulePosition) geom.Rect {
    var box = natural;

    if (size) |s| {
        box.width = @max(1, ruleExtent(s.width, area.width));
        box.height = @max(1, ruleExtent(s.height, area.height));
        box.x = natural.x + @divTrunc(natural.width - box.width, 2);
        box.y = natural.y + @divTrunc(natural.height - box.height, 2);
    }

    if (position) |p| {
        box.x = area.x + ruleOffset(p.x, area.width - box.width);
        box.y = area.y + ruleOffset(p.y, area.height - box.height);
    }

    return box;
}

fn ruleExtent(value: f32, total: i32) i32 {
    const v: f32 = if (value <= 1) value * @as(f32, @floatFromInt(total)) else value;
    return @intFromFloat(@round(std.math.clamp(v, 0, 1 << 20)));
}

fn ruleOffset(value: f32, free: i32) i32 {
    if (value > 1) return @intFromFloat(@round(@min(value, 1 << 20)));
    return @intFromFloat(@round(value * @as(f32, @floatFromInt(@max(0, free)))));
}

pub fn desktopClearance(box: geom.Rect, dir: geom.Direction, output: *const Output) i32 {
    return switch (dir) {
        .left, .right => output.width + @max(0, box.width),
        .up, .down => output.height + @max(0, box.height),
    };
}

pub fn useDefaultConfig() void {
    wm.config = .{};
    wm.gpa = std.testing.allocator;
}

test "place gives equal gaps regardless of how the area was divided" {
    useDefaultConfig();
    const border = borderWidth();

    const area: geom.Rect = .{ .x = 10, .y = 10, .width = 200, .height = 100 };

    const left = place(.{ .x = 10, .y = 10, .width = 100, .height = 100 }, area, .{}, .{});
    const right = place(.{ .x = 110, .y = 10, .width = 100, .height = 100 }, area, .{}, .{});

    const left_border_end = left.content.x + left.content.width + border;
    const right_border_start = right.content.x - border;
    try std.testing.expectEqual(between(), right_border_start - left_border_end);

    try std.testing.expectEqual(area.x + border, left.content.x);
    try std.testing.expectEqual(
        area.x + area.width - border,
        right.content.x + right.content.width,
    );

    try std.testing.expect(left.tiled.right and !left.tiled.left);
    try std.testing.expect(right.tiled.left and !right.tiled.right);
    try std.testing.expect(!left.tiled.top and !left.tiled.bottom);
}

test "keepReachable leaves a grabbable strip on screen" {
    useDefaultConfig();

    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 1000, .height = 1000 };

    const off_right = placeFloat(.{ .x = 5000, .y = 100, .width = 400, .height = 300 }, area, .{});
    try std.testing.expect(off_right.content.x < area.x + area.width);
    try std.testing.expect(off_right.content.x + off_right.content.width > area.x + area.width);

    const off_left = placeFloat(.{ .x = -5000, .y = 100, .width = 400, .height = 300 }, area, .{});
    try std.testing.expect(off_left.content.x + off_left.content.width > area.x);

    const inside: geom.Rect = .{ .x = 100, .y = 100, .width = 400, .height = 300 };
    try std.testing.expect(placeFloat(inside, area, .{}).content.eql(inside));
}

test "sticks absorbs the pixel lost to integer subdivision" {
    useDefaultConfig();

    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 101 };

    const lower = place(.{ .x = 0, .y = 50, .width = 100, .height = 50 }, area, .{}, .{});
    try std.testing.expect(!lower.tiled.bottom);
    try std.testing.expect(lower.tiled.top);
}

test "clamp centers a window that cannot shrink to its box" {
    useDefaultConfig();

    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 400, .height = 400 };
    const box: geom.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 400 };

    const wide = place(box, area, .{ .min = .{ .width = 200, .height = 0 } }, .{});
    try std.testing.expectEqual(@as(i32, 200), wide.content.width);

    try std.testing.expect(wide.content.x >= area.x);
    try std.testing.expect(wide.content.x + wide.content.width <= area.x + area.width);
}

test "between borders only the edges facing a tile or a bar" {
    useDefaultConfig();
    wm.config.border.style = .between;
    const border = borderWidth();
    const half = @divExact(between(), 2);

    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 200, .height = 100 };
    const top_bar: geom.Edges = .{ .top = true };

    const left = place(.{ .x = 0, .y = 0, .width = 100, .height = 100 }, area, .{}, top_bar);
    const right = place(.{ .x = 100, .y = 0, .width = 100, .height = 100 }, area, .{}, top_bar);

    try std.testing.expect(left.borders.eql(.{ .top = true, .right = true }));
    try std.testing.expect(right.borders.eql(.{ .top = true, .left = true }));

    // A side without a border gives its inset back to the content.
    try std.testing.expectEqual(area.x, left.content.x);
    try std.testing.expectEqual(area.y + border, left.content.y);
    try std.testing.expectEqual(area.y + area.height, left.content.y + left.content.height);
    try std.testing.expectEqual(100 - half - border, left.content.x + left.content.width);
    try std.testing.expectEqual(area.x + area.width, right.content.x + right.content.width);

    const lone = place(area, area, .{}, .{});
    try std.testing.expect(lone.borders.eql(.{}));
    try std.testing.expect(lone.content.eql(area));

    const side_bar = place(area, area, .{}, .{ .left = true });
    try std.testing.expect(side_bar.borders.eql(.{ .left = true }));
    try std.testing.expectEqual(area.x + border, side_bar.content.x);
}

test "all style borders every edge whatever the bar" {
    useDefaultConfig();
    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 200, .height = 100 };
    const lone = place(area, area, .{}, .{ .top = true });
    try std.testing.expect(lone.borders.eql(all_edges));
    try std.testing.expectEqual(area.x + borderWidth(), lone.content.x);
}

test "outer gaps: bar override, and none on bare edges with between borders" {
    useDefaultConfig();
    try std.testing.expectEqual(edge(), outerGap(true));
    try std.testing.expectEqual(edge(), outerGap(false));

    wm.config.gaps.bar = 0;
    try std.testing.expectEqual(@as(i32, 0), outerGap(true));
    try std.testing.expectEqual(edge(), outerGap(false));

    wm.config.border.style = .between;
    wm.config.gaps.bar = null;
    try std.testing.expectEqual(edge(), outerGap(true));
    try std.testing.expectEqual(@as(i32, 0), outerGap(false));

    var output = testOutput(1000, 0, 1920, 1080);
    output.usable = .{ .x = 1000, .y = 34, .width = 1920, .height = 1046 };
    try std.testing.expect(workArea(&output).eql(.{
        .x = 0,
        .y = 34 + edge(),
        .width = 1920,
        .height = 1046 - edge(),
    }));
}

fn testOutput(x: i32, y: i32, width: i32, height: i32) Output {
    var output: Output = undefined;
    output.x = x;
    output.y = y;
    output.width = width;
    output.height = height;
    return output;
}

test "showDesktopDirection uses the tiled escape direction when not floating" {
    const output = testOutput(0, 0, 1000, 1000);
    const box: geom.Rect = .{ .x = 0, .y = 0, .width = 500, .height = 1000 };

    try std.testing.expectEqual(
        geom.Direction.left,
        showDesktopDirection(false, .left, box, &output, .{}),
    );
}

test "showDesktopDirection picks a float quadrant direction" {
    const output = testOutput(0, 0, 1000, 1000);
    // box center is (800, 500), output center is (500, 500): straight right.
    const box: geom.Rect = .{ .x = 700, .y = 400, .width = 200, .height = 200 };

    try std.testing.expectEqual(
        geom.Direction.right,
        showDesktopDirection(true, null, box, &output, .{}),
    );
}

test "showDesktopDirection falls back away from a bar when nothing else applies" {
    const output = testOutput(0, 0, 1000, 1000);

    try std.testing.expectEqual(
        geom.Direction.down,
        showDesktopDirection(true, null, geom.Rect.zero, &output, .{ .top = true }),
    );
    try std.testing.expectEqual(
        geom.Direction.up,
        showDesktopDirection(false, null, geom.Rect.zero, &output, .{ .bottom = true }),
    );
    try std.testing.expectEqual(
        geom.Direction.right,
        showDesktopDirection(false, null, geom.Rect.zero, &output, .{ .left = true }),
    );
    try std.testing.expectEqual(
        geom.Direction.left,
        showDesktopDirection(false, null, geom.Rect.zero, &output, .{ .right = true }),
    );
}

test "scratchHidden swaps the scratchpad and the workspace it covers" {
    try std.testing.expect(scratchHidden(false, .inside, false));
    try std.testing.expect(!scratchHidden(true, .inside, false));

    try std.testing.expect(scratchHidden(true, .covered, false));
    try std.testing.expect(!scratchHidden(false, .covered, false));

    try std.testing.expect(!scratchHidden(true, .elsewhere, false));
    try std.testing.expect(!scratchHidden(false, .elsewhere, false));

    try std.testing.expect(scratchHidden(true, .inside, true));
    try std.testing.expect(scratchHidden(false, .elsewhere, true));
}

test "desktopClearance measures the full off-screen distance" {
    const output = testOutput(0, 0, 1000, 600);
    const box: geom.Rect = .{ .x = 0, .y = 0, .width = 200, .height = 100 };

    try std.testing.expectEqual(@as(i32, 1200), desktopClearance(box, .left, &output));
    try std.testing.expectEqual(@as(i32, 1200), desktopClearance(box, .right, &output));
    try std.testing.expectEqual(@as(i32, 700), desktopClearance(box, .up, &output));
    try std.testing.expectEqual(@as(i32, 700), desktopClearance(box, .down, &output));
}

test "resizeEdges picks the grabbed quadrant's corner" {
    const box: geom.Rect = .{ .x = 100, .y = 100, .width = 200, .height = 100 };

    try std.testing.expect(resizeEdges(box, .{ .x = 110, .y = 110 }).eql(.{ .left = true, .top = true }));
    try std.testing.expect(resizeEdges(box, .{ .x = 290, .y = 110 }).eql(.{ .right = true, .top = true }));
    try std.testing.expect(resizeEdges(box, .{ .x = 110, .y = 190 }).eql(.{ .left = true, .bottom = true }));
    try std.testing.expect(resizeEdges(box, .{ .x = 290, .y = 190 }).eql(.{ .right = true, .bottom = true }));
    // the center itself belongs to the bottom-right cell.
    try std.testing.expect(resizeEdges(box, box.center()).eql(.{ .right = true, .bottom = true }));
}

test "overshoot fills rounding gaps, grows and stops" {
    const slot: geom.Size = .{ .width = 100, .height = 100 };
    const zero = geom.Size.zero;

    // a filled slot keeps the overshoot that filled it.
    try std.testing.expect(overshoot(slot, slot, zero).?.eql(zero));
    const kept: geom.Size = .{ .width = 8, .height = 0 };
    try std.testing.expect(overshoot(slot, .{ .width = 104, .height = 100 }, kept).?.eql(kept));

    // each side on its own, doubling while the client stays short.
    const first = overshoot(slot, .{ .width = 95, .height = 100 }, zero).?;
    try std.testing.expect(first.eql(.{ .width = 5, .height = 0 }));
    const second = overshoot(slot, .{ .width = 95, .height = 100 }, first).?;
    try std.testing.expect(second.eql(.{ .width = 10, .height = 0 }));

    // a client that never fills it reaches a fixpoint.
    var last = zero;
    for (0..10) |_| last = overshoot(slot, .{ .width = 95, .height = 95 }, last).?;
    try std.testing.expect(overshoot(slot, .{ .width = 95, .height = 95 }, last).?.eql(last));

    // too far off to be rounding.
    try std.testing.expect(overshoot(slot, .{ .width = 30, .height = 100 }, zero) == null);
}

test "resizeBox moves only the dragged edges" {
    const start: geom.Rect = .{ .x = 100, .y = 100, .width = 200, .height = 100 };

    // top-left dragged up and left: grows, bottom-right corner fixed.
    try std.testing.expect(resizeBox(start, -20, -10, .{ .left = true, .top = true }, .{})
        .eql(.{ .x = 80, .y = 90, .width = 220, .height = 110 }));
    // top-left dragged in: shrinks, bottom-right corner still fixed.
    try std.testing.expect(resizeBox(start, 30, 20, .{ .left = true, .top = true }, .{})
        .eql(.{ .x = 130, .y = 120, .width = 170, .height = 80 }));
    // bottom-right behaves as it always did.
    try std.testing.expect(resizeBox(start, 30, 20, .{ .right = true, .bottom = true }, .{})
        .eql(.{ .x = 100, .y = 100, .width = 230, .height = 120 }));
    // top-right: x fixed, y follows.
    try std.testing.expect(resizeBox(start, 10, -10, .{ .right = true, .top = true }, .{})
        .eql(.{ .x = 100, .y = 90, .width = 210, .height = 110 }));
}

test "resizeBox keeps the opposite edge when the hints stop it" {
    const start: geom.Rect = .{ .x = 100, .y = 100, .width = 200, .height = 100 };
    const limits: Limits = .{
        .min = .{ .width = 150, .height = 80 },
        .max = .{ .width = 250, .height = 120 },
    };

    // shrinking from the left past the minimum: the right edge stays at 300.
    const small = resizeBox(start, 500, 500, .{ .left = true, .top = true }, limits);
    try std.testing.expect(small.eql(.{ .x = 150, .y = 120, .width = 150, .height = 80 }));

    // growing from the left past the maximum: the right edge still stays.
    const big = resizeBox(start, -500, -500, .{ .left = true, .top = true }, limits);
    try std.testing.expect(big.eql(.{ .x = 50, .y = 80, .width = 250, .height = 120 }));

    // without hints a window never collapses below one pixel.
    const tiny = resizeBox(start, 1000, 0, .{ .left = true, .top = true }, .{});
    try std.testing.expectEqual(@as(i32, 1), tiny.width);
    try std.testing.expectEqual(@as(i32, 299), tiny.x);
}

test "directional focus returns to the window it came from" {
    // a | b over c: from a going right, b and c are both adjacent.
    const a: geom.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 200 };
    const b: geom.Rect = .{ .x = 110, .y = 0, .width = 100, .height = 95 };
    const c: geom.Rect = .{ .x = 110, .y = 105, .width = 100, .height = 95 };

    const rb = reach(a, b, .right).?;
    const rc = reach(a, c, .right).?;
    try std.testing.expectEqual(@as(i32, 10), rb.gap);
    try std.testing.expect(reach(a, b, .left) == null);
    try std.testing.expect(reach(b, c, .right) == null);

    // Never focused: the wider overlap wins (equal here, so the first stays).
    const nb: Directional = .{ .reach = rb, .serial = 0 };
    const nc: Directional = .{ .reach = rc, .serial = 0 };
    try std.testing.expect(preferDirectional(nb, null, 10, 8));
    try std.testing.expect(!preferDirectional(nc, nb, 10, 8));

    // c was focused last: it wins over b.
    const fc: Directional = .{ .reach = rc, .serial = 5 };
    try std.testing.expect(preferDirectional(fc, nb, 10, 8));

    // Something much farther never wins, however recent.
    const far: Directional = .{ .reach = .{ .gap = 300, .overlap = 200 }, .serial = 99 };
    try std.testing.expect(!preferDirectional(far, nb, 10, 8));
}

test "ruleBox sizes by fraction or pixels and positions in the free space" {
    const area: geom.Rect = .{ .x = 0, .y = 30, .width = 1000, .height = 500 };
    const natural: geom.Rect = .{ .x = 400, .y = 230, .width = 200, .height = 100 };

    try std.testing.expectEqual(natural, ruleBox(area, natural, null, null));

    // Half the area, centered on the natural box.
    const half = ruleBox(area, natural, .{ .width = 0.5, .height = 0.5 }, null);
    try std.testing.expectEqual(geom.Rect{ .x = 250, .y = 155, .width = 500, .height = 250 }, half);

    // Pixels, pinned bottom-right (1 = flush with the far edge).
    const px = ruleBox(area, natural, .{ .width = 300, .height = 200 }, .{ .x = 1, .y = 1 });
    try std.testing.expectEqual(geom.Rect{ .x = 700, .y = 330, .width = 300, .height = 200 }, px);

    // Pixel position from the work area's corner, natural size.
    const at = ruleBox(area, natural, null, .{ .x = 20, .y = 10 });
    try std.testing.expectEqual(geom.Rect{ .x = 20, .y = 40, .width = 200, .height = 100 }, at);
}

test "placeWith drops borders and their inset" {
    useDefaultConfig();
    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 200, .height = 100 };
    const bare = placeWith(area, area, .{}, .{}, false);
    try std.testing.expect(bare.borders.eql(.{}));
    try std.testing.expectEqual(area, bare.content);
}

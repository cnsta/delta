const std = @import("std");

const wm = &@import("../Delta.zig").instance;
const geom = @import("../util/geom.zig");

const rules = @import("rules.zig");

const Window = @import("../Window.zig");

const Dwindle = @This();

root: ?Node = null,
area: geom.Rect = geom.Rect.zero,

pub const Split = enum { vertical, horizontal };

pub const Node = union(enum) {
    window: *Window,
    branch: *Branch,
};

pub const Branch = struct {
    parent: ?*Branch = null,
    children: [2]Node,
    split: Split,
    ratio: f32 = 0.5,
    pinned: bool = false,

    rect: geom.Rect = geom.Rect.zero,
};

/// A member window's state (`Window.tile.dwindle`): its parent branch (null
/// for the root) and the layout it belongs to, which makes `contains` O(1).
/// So a Dwindle with members must not be moved or copied (Workspace holds
/// its layout in place).
pub const Leaf = struct {
    parent: ?*Branch = null,
    owner: *const Dwindle,
};

/// A planned drag-to-tile drop (see `planDrop`).
pub const Drop = struct {
    target: *Window,
    /// null = the middle: swap.
    zone: ?Zone,
    landing: geom.Rect,
};

const ratio_min = 0.05;
const ratio_max = 0.95;
const min_pane = 64;
const edge_fraction: f32 = 0.3;

// -- queries -------------------------------------------------------------

pub fn isEmpty(layout: *const Dwindle) bool {
    return layout.root == null;
}

pub fn contains(layout: *const Dwindle, window: *const Window) bool {
    return switch (window.tile) {
        .dwindle => |leaf| leaf.owner == layout,
        else => false,
    };
}

/// Calls `visit(context, window)` for every leaf, left to right.
pub fn eachWindow(
    layout: *const Dwindle,
    context: anytype,
    comptime visit: fn (@TypeOf(context), *Window) void,
) void {
    const root = layout.root orelse return;
    walk(root, context, visit);
}

fn walk(node: Node, context: anytype, comptime visit: fn (@TypeOf(context), *Window) void) void {
    switch (node) {
        .window => |w| visit(context, w),
        .branch => |b| {
            walk(b.children[0], context, visit);
            walk(b.children[1], context, visit);
        },
    }
}

pub fn windowAt(layout: *Dwindle, point: geom.Point) ?*Window {
    const tile = layout.tileAt(point) orelse return null;
    return tile.window;
}

pub fn leafRect(layout: *const Dwindle, window: *Window) geom.Rect {
    if (!layout.contains(window)) return geom.Rect.zero;
    return layout.rectOf(.{ .window = window });
}

fn rectOf(layout: *const Dwindle, node: Node) geom.Rect {
    const parent = parentOf(node) orelse return layout.area;
    const halves = subdivide(layout.rectOf(.{ .branch = parent }), parent.split, parent.ratio);
    return halves[indexOf(parent, node)];
}

pub fn tileAt(layout: *Dwindle, point: geom.Point) ?struct {
    window: *Window,
    rect: geom.Rect,
} {
    var node = layout.root orelse return null;
    var rect = layout.area;

    while (true) {
        switch (node) {
            .window => |w| return .{ .window = w, .rect = rect },
            .branch => |b| {
                const halves = subdivide(rect, b.split, b.ratio);
                if (halves[0].contains(point)) {
                    node = b.children[0];
                    rect = halves[0];
                } else {
                    node = b.children[1];
                    rect = halves[1];
                }
            },
        }
    }
}

// -- tree mutation -------------------------------------------------------

pub fn insert(layout: *Dwindle, window: *Window, near: ?*Window, cursor: ?geom.Point) void {
    window.tile = .{ .dwindle = .{ .owner = layout } };

    const root = layout.root orelse {
        layout.root = .{ .window = window };
        return;
    };

    // A near window outside the tree (a float) must not be split onto:
    // with no parent it looks like the root and would replace the tree.
    const member = if (near) |n| (if (layout.contains(n)) n else null) else null;
    const pointed = if (cursor) |c| layout.windowAt(c) else null;
    const target = member orelse pointed orelse firstWindow(root);
    if (target == window) return;

    const tile = layout.leafRect(target);
    const box = if (tile.width > 0 and tile.height > 0) tile else layout.area;
    const split = splitFor(box);

    var before = false;
    if (cursor) |c| {
        const middle = box.center();
        before = switch (split) {
            .vertical => c.x < middle.x,
            .horizontal => c.y < middle.y,
        };
    }

    _ = layout.splitOnto(window, target, split, before);
    layout.orient();
}

fn orient(layout: *Dwindle) void {
    const root = layout.root orelse return;
    orientNode(root, layout.area);
}

fn orientNode(node: Node, rect: geom.Rect) void {
    const b = switch (node) {
        .window => return,
        .branch => |b| b,
    };
    if (rect.width == 0 or rect.height == 0) return;

    if (!b.pinned) b.split = splitFor(rect);

    const halves = subdivide(rect, b.split, b.ratio);
    orientNode(b.children[0], halves[0]);
    orientNode(b.children[1], halves[1]);
}

fn splitFor(box: geom.Rect) Split {
    if (box.width == 0 or box.height == 0) return .vertical;

    const bias = wm.config.layout.split_bias;
    const wide = @as(f32, @floatFromInt(box.width)) >
        @as(f32, @floatFromInt(box.height)) * bias;

    return if (wide) .vertical else .horizontal;
}

fn splitOnto(layout: *Dwindle, window: *Window, target: *Window, split: Split, before: bool) *Branch {
    // `window` is the new leaf (fresh from insert, or removed by dropOnto).
    window.tile = .{ .dwindle = .{ .owner = layout } };
    const parent = branchOf(target);
    const index = if (parent) |p| indexOf(p, .{ .window = target }) else 0;

    const first: Node = if (before) .{ .window = window } else .{ .window = target };
    const second: Node = if (before) .{ .window = target } else .{ .window = window };

    const branch = wm.gpa.create(Branch) catch std.process.fatal("Out of memory.", .{});
    branch.* = .{
        .parent = parent,
        .children = .{ first, second },
        .split = split,
    };
    setParent(first, branch);
    setParent(second, branch);

    if (parent) |p| {
        p.children[index] = .{ .branch = branch };
    } else {
        layout.root = .{ .branch = branch };
    }

    return branch;
}

pub fn remove(layout: *Dwindle, window: *Window) void {
    if (!layout.contains(window)) return;

    const parent = branchOf(window) orelse {
        layout.root = null;
        window.tile = .none;
        return;
    };

    const index = indexOf(parent, .{ .window = window });
    const sibling = parent.children[index ^ 1];
    const grandparent = parent.parent;

    setParent(sibling, grandparent);
    if (grandparent) |g| {
        g.children[indexOf(g, .{ .branch = parent })] = sibling;
    } else {
        layout.root = sibling;
    }

    wm.gpa.destroy(parent);
    window.tile = .none;

    layout.orient();
}

pub fn toggleSplit(layout: *Dwindle, window: *Window) bool {
    if (!layout.contains(window)) return false;
    const branch = branchOf(window) orelse return false;

    branch.split = switch (branch.split) {
        .vertical => .horizontal,
        .horizontal => .vertical,
    };
    branch.pinned = true;

    return true;
}

pub fn swap(layout: *Dwindle, a: *Window, b: *Window) void {
    if (a == b) return;
    if (!layout.contains(a) or !layout.contains(b)) return;

    const pa = branchOf(a);
    const pb = branchOf(b);
    const ia = if (pa) |p| indexOf(p, .{ .window = a }) else 0;
    const ib = if (pb) |p| indexOf(p, .{ .window = b }) else 0;

    if (pa) |p| {
        p.children[ia] = .{ .window = b };
    } else {
        layout.root = .{ .window = b };
    }
    if (pb) |p| {
        p.children[ib] = .{ .window = a };
    } else {
        layout.root = .{ .window = a };
    }

    setBranch(a, pb);
    setBranch(b, pa);
}

/// Where dropping `window` at `point` (layout coordinates) would land it,
/// or null when it changes nothing.
pub fn planDrop(layout: *Dwindle, window: *Window, point: geom.Point) ?Drop {
    if (!layout.area.contains(point)) return null;
    const hit = layout.tileAt(point) orelse return null;
    const zone = dropZone(hit.rect, point);
    const landing = layout.dropLanding(window, hit.window, zone) orelse return null;
    return .{ .target = hit.window, .zone = zone, .landing = landing };
}

pub fn drop(layout: *Dwindle, window: *Window, plan: Drop) void {
    layout.dropOnto(window, plan.target, plan.zone);
}

/// Edge zone: split `target` and put `window` on that side. Middle (`zone`
/// null): swap. No-op when it would rebuild the current layout.
pub fn dropOnto(layout: *Dwindle, window: *Window, target: *Window, zone: ?Zone) void {
    if (window == target) return;
    if (!layout.contains(window) or !layout.contains(target)) return;

    const z = zone orelse {
        layout.swap(window, target);
        return;
    };
    if (dropUnchanged(window, target, z)) return;

    layout.remove(window);
    layout.splitOnto(window, target, z.split, z.before).pinned = true;
}

/// Where `dropOnto(window, target, zone)` would put `window`, in layout
/// coordinates, or null if the drop changes nothing. Pure: it mirrors
/// `remove` (sibling takes the parent's rect, `orient` re-derives unpinned
/// splits) and `splitOnto` (ratio 0.5) without touching the tree.
pub fn dropLanding(layout: *const Dwindle, window: *Window, target: *Window, zone: ?Zone) ?geom.Rect {
    if (window == target) return null;
    if (!layout.contains(window) or !layout.contains(target)) return null;

    const z = zone orelse return layout.leafRect(target);
    if (dropUnchanged(window, target, z)) return null;

    // The target's ancestors, root first.
    var path: [64]*Branch = undefined;
    var depth: usize = 0;
    var up = branchOf(target);
    while (up) |b| : (up = b.parent) {
        if (depth == path.len) return null;
        path[depth] = b;
        depth += 1;
    }

    var rect = layout.area;
    var node: Node = .{ .window = target };
    var frozen = false; // `orientNode` stops at a zero-size rect
    var i = depth;
    while (i > 0) {
        i -= 1;
        const b = path[i];
        const child: Node = if (i == 0) .{ .window = target } else .{ .branch = path[i - 1] };
        node = child;

        // The branch holding `window` disappears: its other child takes it all.
        if (isWindow(b.children[0], window) or isWindow(b.children[1], window)) continue;

        if (rect.width == 0 or rect.height == 0) frozen = true;
        const split = if (b.pinned or frozen) b.split else splitFor(rect);
        rect = subdivide(rect, split, b.ratio)[indexOf(b, child)];
    }
    std.debug.assert(eql(node, .{ .window = target }));

    return subdivide(rect, z.split, 0.5)[if (z.before) 0 else 1];
}

/// `window` already sits on that side of its sibling `target`.
fn dropUnchanged(window: *Window, target: *Window, zone: Zone) bool {
    const parent = branchOf(window) orelse return false;
    if (branchOf(target) != parent) return false;
    return zone.split == parent.split and
        zone.before == (indexOf(parent, .{ .window = window }) == 0);
}

fn isWindow(node: Node, window: *Window) bool {
    return switch (node) {
        .window => |w| w == window,
        .branch => false,
    };
}

pub fn dropZone(tile: geom.Rect, point: geom.Point) ?Zone {
    const top = point.y - tile.y;
    const left = point.x - tile.x;
    const right = tile.x + tile.width - point.x;
    const bottom = tile.y + tile.height - point.y;

    var closest = top;
    var zone: Zone = .{ .split = .horizontal, .before = true };

    if (left < closest) {
        closest = left;
        zone = .{ .split = .vertical, .before = true };
    }
    if (right < closest) {
        closest = right;
        zone = .{ .split = .vertical, .before = false };
    }
    if (bottom < closest) {
        closest = bottom;
        zone = .{ .split = .horizontal, .before = false };
    }

    const thickness = scale(@min(tile.width, tile.height), edge_fraction);
    if (closest > thickness) return null;

    return zone;
}

pub const Zone = struct {
    split: Split,
    before: bool,
};

// -- arrangement ---------------------------------------------------------

/// `bar`: output edges with an exclusive layer, for `.between` borders.
pub fn arrange(layout: *Dwindle, area: geom.Rect, bar: geom.Edges) void {
    const resized = !area.size().eql(layout.area.size());
    layout.area = area;
    if (resized) layout.orient();

    const root = layout.root orelse return;
    place(root, area, area, bar);
}

fn place(node: Node, rect: geom.Rect, area: geom.Rect, bar: geom.Edges) void {
    switch (node) {
        .window => |w| w.applyPlacement(rules.placeWith(rect, area, w.limits, bar, w.bordered())),
        .branch => |b| {
            b.rect = rect;
            const halves = subdivide(rect, b.split, b.ratio);
            place(b.children[0], halves[0], area, bar);
            place(b.children[1], halves[1], area, bar);
        },
    }
}

fn subdivide(rect: geom.Rect, split: Split, ratio: f32) [2]geom.Rect {
    switch (split) {
        .vertical => {
            const cut = std.math.clamp(scale(rect.width, ratio), 0, rect.width);
            return .{
                .{ .x = rect.x, .y = rect.y, .width = cut, .height = rect.height },
                .{ .x = rect.x + cut, .y = rect.y, .width = rect.width - cut, .height = rect.height },
            };
        },
        .horizontal => {
            const cut = std.math.clamp(scale(rect.height, ratio), 0, rect.height);
            return .{
                .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = cut },
                .{ .x = rect.x, .y = rect.y + cut, .width = rect.width, .height = rect.height - cut },
            };
        },
    }
}

fn scale(extent: i32, ratio: f32) i32 {
    return @intFromFloat(@as(f32, @floatFromInt(extent)) * ratio);
}

// -- resizing ------------------------------------------------------------

pub fn resize(layout: *Dwindle, window: *Window, dx: i32, dy: i32) void {
    if (!layout.contains(window)) return;
    if (dx != 0) {
        if (nearestSide(window, .vertical)) |side| {
            applyRatio(side.branch, ratioDelta(side.grow(dx), side.branch.rect.width));
        }
    }
    if (dy != 0) {
        if (nearestSide(window, .horizontal)) |side| {
            applyRatio(side.branch, ratioDelta(side.grow(dy), side.branch.rect.height));
        }
    }
}

const Side = struct {
    branch: *Branch,
    /// Which child subtree holds the window.
    index: u1,

    /// The ratio change (in pixels) that grows that child by `pixels`.
    fn grow(side: Side, pixels: i32) i32 {
        return if (side.index == 0) pixels else -pixels;
    }
};

fn nearestSide(window: *Window, want: Split) ?Side {
    var node: Node = .{ .window = window };
    while (parentOf(node)) |b| : (node = .{ .branch = b }) {
        if (b.split == want) return .{ .branch = b, .index = indexOf(b, node) };
    }
    return null;
}

pub fn resizeEdge(layout: *Dwindle, window: *Window, dx: i32, dy: i32, edges: rules.Edges) void {
    if (!layout.contains(window)) return;
    if (dx != 0) {
        const side: ?u1 = if (edges.left) 1 else if (edges.right) 0 else null;
        if (splitBeside(window, .vertical, side) orelse nearest(window, .vertical)) |branch| {
            applyRatio(branch, ratioDelta(dx, branch.rect.width));
        }
    }
    if (dy != 0) {
        const side: ?u1 = if (edges.top) 1 else if (edges.bottom) 0 else null;
        if (splitBeside(window, .horizontal, side) orelse nearest(window, .horizontal)) |branch| {
            applyRatio(branch, ratioDelta(dy, branch.rect.height));
        }
    }
}

fn splitBeside(window: *Window, want: Split, index: ?u1) ?*Branch {
    const i = index orelse return null;
    var node: Node = .{ .window = window };
    while (parentOf(node)) |b| : (node = .{ .branch = b }) {
        if (b.split == want and indexOf(b, node) == i) return b;
    }
    return null;
}

fn ratioDelta(pixels: i32, extent: i32) f32 {
    if (extent <= 0) return 0;
    return @as(f32, @floatFromInt(pixels)) / @as(f32, @floatFromInt(extent));
}

fn applyRatio(branch: *Branch, delta: f32) void {
    if (delta == 0) return;

    const extent = switch (branch.split) {
        .vertical => branch.rect.width,
        .horizontal => branch.rect.height,
    };
    if (extent <= 0) return;

    const first = minExtent(branch.children[0], branch.split);
    const second = minExtent(branch.children[1], branch.split);

    const low = @max(ratio_min, ratioDelta(first, extent));
    const high = @min(ratio_max, 1 - ratioDelta(second, extent));

    if (low > high) return;

    branch.ratio = std.math.clamp(branch.ratio + delta, low, high);
}

fn minExtent(node: Node, axis: Split) i32 {
    switch (node) {
        .window => |w| {
            const wanted = switch (axis) {
                .vertical => w.limits.min.width,
                .horizontal => w.limits.min.height,
            };
            return @max(min_pane, wanted + 2 * rules.borderWidth() + rules.between());
        },
        .branch => |b| {
            const first = minExtent(b.children[0], axis);
            const second = minExtent(b.children[1], axis);
            return if (b.split == axis) first + second else @max(first, second);
        },
    }
}

// -- node helpers --------------------------------------------------------

fn nearest(window: *Window, want: Split) ?*Branch {
    var node: Node = .{ .window = window };
    while (parentOf(node)) |b| : (node = .{ .branch = b }) {
        if (b.split == want) return b;
    }
    return null;
}

pub fn escapeDirection(layout: *Dwindle, window: *Window, blocked: geom.Edges) ?geom.Direction {
    if (!layout.contains(window)) return null;
    const branch = branchOf(window) orelse return null;

    const natural = sideDirection(branch.split, indexOf(branch, .{ .window = window }));
    if (!blocked.blocks(natural)) return natural;

    const cross: Split = if (branch.split == .vertical) .horizontal else .vertical;
    var node: Node = .{ .window = window };
    while (parentOf(node)) |b| : (node = .{ .branch = b }) {
        if (b.split != cross) continue;
        const alt = sideDirection(b.split, indexOf(b, node));
        return if (!blocked.blocks(alt)) alt else null;
    }
    return null;
}

fn sideDirection(split: Split, index: u1) geom.Direction {
    return switch (split) {
        .vertical => if (index == 0) .left else .right,
        .horizontal => if (index == 0) .up else .down,
    };
}

fn firstWindow(node: Node) *Window {
    var current = node;
    while (true) {
        switch (current) {
            .window => |w| return w,
            .branch => |b| current = b.children[0],
        }
    }
}

fn parentOf(node: Node) ?*Branch {
    return switch (node) {
        .window => |w| branchOf(w),
        .branch => |b| b.parent,
    };
}

fn branchOf(window: *const Window) ?*Branch {
    return switch (window.tile) {
        .dwindle => |leaf| leaf.parent,
        else => null,
    };
}

/// Only for members: membership is set by `insert` and cleared by `remove`.
fn setBranch(window: *Window, parent: ?*Branch) void {
    window.tile.dwindle.parent = parent;
}

fn setParent(node: Node, parent: ?*Branch) void {
    switch (node) {
        .window => |w| setBranch(w, parent),
        .branch => |b| b.parent = parent,
    }
}

fn eql(a: Node, b: Node) bool {
    return switch (a) {
        .window => |aw| switch (b) {
            .window => |bw| aw == bw,
            .branch => false,
        },
        .branch => |ab| switch (b) {
            .window => false,
            .branch => |bb| ab == bb,
        },
    };
}

fn indexOf(parent: *Branch, child: Node) u1 {
    if (eql(parent.children[0], child)) return 0;

    std.debug.assert(eql(parent.children[1], child));
    return 1;
}

test "subdivide halves tile the original exactly" {
    for ([_]i32{ 1, 2, 3, 99, 100, 1439, 2560 }) |extent| {
        for ([_]f32{ 0.05, 0.5, 0.5001, 0.95 }) |ratio| {
            const rect: geom.Rect = .{ .x = 7, .y = 11, .width = extent, .height = extent };

            const v = subdivide(rect, .vertical, ratio);
            try std.testing.expectEqual(rect.width, v[0].width + v[1].width);
            try std.testing.expectEqual(v[0].x + v[0].width, v[1].x);
            try std.testing.expectEqual(rect.x, v[0].x);

            const h = subdivide(rect, .horizontal, ratio);
            try std.testing.expectEqual(rect.height, h[0].height + h[1].height);
            try std.testing.expectEqual(h[0].y + h[0].height, h[1].y);
            try std.testing.expectEqual(rect.y, h[0].y);
        }
    }
}

test "subdivide halves never both contain the shared edge" {
    const rect: geom.Rect = .{ .x = 0, .y = 0, .width = 101, .height = 101 };
    const halves = subdivide(rect, .vertical, 0.5);

    const edge: geom.Point = .{ .x = halves[1].x, .y = 50 };
    try std.testing.expect(!halves[0].contains(edge));
    try std.testing.expect(halves[1].contains(edge));
}

test "an insert into an unarranged layout splits vertically" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var a: Window = undefined;
    var b: Window = undefined;

    a.tile = .none;
    a.slot = geom.Rect.zero;
    b.tile = .none;
    b.slot = geom.Rect.zero;

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);

    defer wm.gpa.destroy(layout.root.?.branch);

    try std.testing.expectEqual(Split.vertical, layout.root.?.branch.split);
}

test "dropping on an edge changes the split, dropping in the middle swaps" {
    rules.useDefaultConfig();

    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 1000, .height = 500 };

    var layout: Dwindle = .{};
    var a: Window = undefined;
    var b: Window = undefined;

    a.tile = .none;
    a.slot = geom.Rect.zero;
    b.tile = .none;
    b.slot = geom.Rect.zero;

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    layout.area = area;

    try std.testing.expectEqual(Split.vertical, layout.root.?.branch.split);

    const tile: geom.Rect = .{ .x = 500, .y = 0, .width = 500, .height = 500 };
    layout.dropOnto(&a, &b, dropZone(tile, .{ .x = 750, .y = 10 }));

    try std.testing.expectEqual(Split.horizontal, layout.root.?.branch.split);

    try std.testing.expectEqual(&a, layout.root.?.branch.children[0].window);

    defer wm.gpa.destroy(layout.root.?.branch);
}

test "dropZone treats the middle as neutral" {
    const tile: geom.Rect = .{ .x = 100, .y = 100, .width = 400, .height = 400 };

    try std.testing.expect(dropZone(tile, .{ .x = 300, .y = 300 }) == null);

    try std.testing.expectEqual(Split.vertical, dropZone(tile, .{ .x = 110, .y = 300 }).?.split);
    try std.testing.expect(dropZone(tile, .{ .x = 110, .y = 300 }).?.before);

    try std.testing.expectEqual(Split.vertical, dropZone(tile, .{ .x = 490, .y = 300 }).?.split);
    try std.testing.expect(!dropZone(tile, .{ .x = 490, .y = 300 }).?.before);

    try std.testing.expectEqual(Split.horizontal, dropZone(tile, .{ .x = 300, .y = 110 }).?.split);
    try std.testing.expect(dropZone(tile, .{ .x = 300, .y = 490 }).?.split == .horizontal);
}

test "toggleSplit flips the branch holding the window" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var a: Window = undefined;
    var b: Window = undefined;

    a.tile = .none;
    a.slot = geom.Rect.zero;
    b.tile = .none;
    b.slot = geom.Rect.zero;

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    defer wm.gpa.destroy(layout.root.?.branch);

    const before = layout.root.?.branch.split;

    try std.testing.expect(layout.toggleSplit(&b));
    try std.testing.expect(layout.root.?.branch.split != before);

    try std.testing.expect(layout.toggleSplit(&b));
    try std.testing.expectEqual(before, layout.root.?.branch.split);
}

test "toggleSplit on a lone window does nothing" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var a: Window = undefined;
    a.tile = .none;
    a.slot = geom.Rect.zero;

    layout.insert(&a, null, null);

    try std.testing.expect(!layout.toggleSplit(&a));
}

test "escapeDirection: side-by-side windows escape away from each other" {
    var layout: Dwindle = .{};
    var a: Window = undefined;
    var b: Window = undefined;

    var root: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &a }, .{ .window = &b } },
        .split = .vertical,
    };
    attach(&a, &root, &layout);
    attach(&b, &root, &layout);

    try std.testing.expectEqual(geom.Direction.left, layout.escapeDirection(&a, .{}).?);
    try std.testing.expectEqual(geom.Direction.right, layout.escapeDirection(&b, .{}).?);
}

test "escapeDirection: a lone window blocked on its only axis has no escape" {
    var layout: Dwindle = .{};
    var a: Window = undefined;
    var b: Window = undefined;

    var root: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &a }, .{ .window = &b } },
        .split = .vertical,
    };
    attach(&a, &root, &layout);

    try std.testing.expectEqual(@as(?geom.Direction, null), layout.escapeDirection(&a, .{ .left = true }));
}

test "escapeDirection: blocked on its own axis falls back to the cross-axis ancestor" {
    var layout: Dwindle = .{};
    var large: Window = undefined;
    var top: Window = undefined;
    var bottom: Window = undefined;

    var stack: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &top }, .{ .window = &bottom } },
        .split = .horizontal,
    };
    var root: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &large }, .{ .branch = &stack } },
        .split = .vertical,
    };
    stack.parent = &root;

    attach(&large, &root, &layout);
    attach(&top, &stack, &layout);
    attach(&bottom, &stack, &layout);

    // the large windows natural escape is left, away from the stack.
    try std.testing.expectEqual(geom.Direction.left, layout.escapeDirection(&large, .{}).?);

    // with no bar in the way, the stack splits away from each other.
    try std.testing.expectEqual(geom.Direction.up, layout.escapeDirection(&top, .{}).?);
    try std.testing.expectEqual(geom.Direction.down, layout.escapeDirection(&bottom, .{}).?);

    // a bar at the top blocks the top window's natural "up" escape, so it
    // falls back to the root branch's vertical axis, away from `large`.
    try std.testing.expectEqual(geom.Direction.right, layout.escapeDirection(&top, .{ .top = true }).?);

    // the bottom window is unaffected by a top bar.
    try std.testing.expectEqual(geom.Direction.down, layout.escapeDirection(&bottom, .{ .top = true }).?);
}

test "resize: grow enlarges the window from either side of the split" {
    var layout: Dwindle = .{};
    rules.useDefaultConfig();

    var left: Window = undefined;
    var right: Window = undefined;
    left.limits = .{};
    right.limits = .{};

    var root: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &left }, .{ .window = &right } },
        .split = .vertical,
        .rect = .{ .x = 0, .y = 0, .width = 1000, .height = 500 },
    };
    attach(&left, &root, &layout);
    attach(&right, &root, &layout);

    layout.resize(&left, 100, 0); // left grows
    try std.testing.expect(root.ratio > 0.5);

    root.ratio = 0.5;
    layout.resize(&right, 100, 0); // right grows: the split moves left
    try std.testing.expect(root.ratio < 0.5);

    root.ratio = 0.5;
    layout.resize(&left, -100, 0); // left shrinks
    try std.testing.expect(root.ratio < 0.5);

    root.ratio = 0.5;
    layout.resize(&right, -100, 0); // right shrinks: the split moves right
    try std.testing.expect(root.ratio > 0.5);
}

test "resizeEdge moves the split on the dragged side" {
    var layout: Dwindle = .{};
    rules.useDefaultConfig();

    var a = testWindow();
    var b = testWindow();
    var c = testWindow();

    // [ a | [ b | c ] ]
    var inner: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &b }, .{ .window = &c } },
        .split = .vertical,
        .rect = .{ .x = 500, .y = 0, .width = 500, .height = 500 },
    };
    var root: Branch = .{
        .parent = null,
        .children = .{ .{ .window = &a }, .{ .branch = &inner } },
        .split = .vertical,
        .rect = .{ .x = 0, .y = 0, .width = 1000, .height = 500 },
    };
    inner.parent = &root;
    attach(&a, &root, &layout);
    attach(&b, &inner, &layout);
    attach(&c, &inner, &layout);

    // b's left edge is the root split: dragging it left moves that split left.
    layout.resizeEdge(&b, -100, 0, .{ .left = true, .top = true });
    try std.testing.expect(root.ratio < 0.5);
    try std.testing.expectEqual(@as(f32, 0.5), inner.ratio);

    root.ratio = 0.5;
    // b's right edge is the inner split.
    layout.resizeEdge(&b, 100, 0, .{ .right = true, .top = true });
    try std.testing.expect(inner.ratio > 0.5);
    try std.testing.expectEqual(@as(f32, 0.5), root.ratio);

    inner.ratio = 0.5;
    // a has nothing on its left, so its nearest split moves instead.
    layout.resizeEdge(&a, 100, 0, .{ .left = true, .bottom = true });
    try std.testing.expect(root.ratio > 0.5);

    root.ratio = 0.5;
    // no horizontal split anywhere: vertical motion is ignored.
    layout.resizeEdge(&c, 0, 100, .{ .left = true, .bottom = true });
    try std.testing.expectEqual(@as(f32, 0.5), root.ratio);
    try std.testing.expectEqual(@as(f32, 0.5), inner.ratio);
}

fn testWindow() Window {
    var w: Window = undefined;
    w.tile = .none;
    w.slot = geom.Rect.zero;
    w.limits = .{};
    return w;
}

fn testFree(layout: *Dwindle) void {
    while (layout.root) |root| switch (root) {
        .window => |w| layout.remove(w),
        .branch => |b| layout.remove(firstWindow(.{ .branch = b })),
    };
}

fn countLeaf(count: *usize, _: *Window) void {
    count.* += 1;
}

fn leafCount(layout: *const Dwindle) usize {
    var count: usize = 0;
    layout.eachWindow(&count, countLeaf);
    return count;
}

test "contains tells the root window apart from a window outside the tree" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var other: Dwindle = .{};
    var a = testWindow();
    var b = testWindow();
    var float = testWindow();
    var stranger = testWindow();
    var stranger2 = testWindow();

    layout.insert(&a, null, null);
    try std.testing.expect(layout.contains(&a));
    try std.testing.expect(!layout.contains(&float));

    layout.insert(&b, &a, null);
    other.insert(&stranger, null, null);
    other.insert(&stranger2, &stranger, null);
    defer testFree(&layout);
    defer testFree(&other);

    try std.testing.expect(layout.contains(&a));
    try std.testing.expect(layout.contains(&b));
    try std.testing.expect(!layout.contains(&float));
    try std.testing.expect(!layout.contains(&stranger));
    try std.testing.expect(!other.contains(&a));
}

test "inserting next to a float keeps the tiled windows in the tree" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var a = testWindow();
    var b = testWindow();
    var c = testWindow();
    var float = testWindow();
    var new = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    layout.insert(&c, &b, null);
    defer testFree(&layout);

    const old_root = layout.root.?.branch;

    // The float is the most recently focused window, so it is what
    // setWorkspace used to pass as `near`.
    layout.insert(&new, &float, null);

    try std.testing.expectEqual(@as(usize, 4), leafCount(&layout));
    try std.testing.expect(layout.contains(&a));
    try std.testing.expect(layout.contains(&b));
    try std.testing.expect(layout.contains(&c));
    try std.testing.expect(layout.contains(&new));
    try std.testing.expect(!layout.contains(&float));
    try std.testing.expect(float.tile == .none);

    // The new leaf went under the old tree, not above a fresh root.
    try std.testing.expectEqual(old_root, layout.root.?.branch);
}

test "a lone root window stays in the tree when a float is near" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var a = testWindow();
    var float = testWindow();
    var new = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&new, &float, null);
    defer testFree(&layout);

    try std.testing.expectEqual(@as(usize, 2), leafCount(&layout));
    try std.testing.expect(layout.contains(&a));
    try std.testing.expect(!layout.contains(&float));
}

test "swapping with a window outside the tree changes nothing" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var a = testWindow();
    var b = testWindow();
    var float = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    defer testFree(&layout);

    const root = layout.root.?.branch;

    layout.swap(&a, &float);
    layout.swap(&float, &b);

    try std.testing.expectEqual(root, layout.root.?.branch);
    try std.testing.expectEqual(&a, root.children[0].window);
    try std.testing.expectEqual(&b, root.children[1].window);
    try std.testing.expect(float.tile == .none);
}

test "removing a window outside the tree changes nothing" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{};
    var other: Dwindle = .{};
    var a = testWindow();
    var b = testWindow();
    var float = testWindow();
    var x = testWindow();
    var y = testWindow();

    layout.insert(&a, null, null);
    layout.remove(&float);
    try std.testing.expect(layout.contains(&a));

    layout.insert(&b, &a, null);
    other.insert(&x, null, null);
    other.insert(&y, &x, null);
    defer testFree(&layout);
    defer testFree(&other);

    // y has a branch, but it is another tree's.
    layout.remove(&y);
    try std.testing.expectEqual(@as(usize, 2), leafCount(&layout));
    try std.testing.expectEqual(@as(usize, 2), leafCount(&other));
}

test "spawning onto a fresh tile splits it across, never three in a row" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1600, .height = 1000 } };
    var a = testWindow();
    var b = testWindow();
    var c = testWindow();

    // no arrange in between: every slot is still zero, as with several
    // windows mapping in one manage.
    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    layout.insert(&c, &b, null);
    defer testFree(&layout);

    const root = layout.root.?.branch;
    try std.testing.expectEqual(Split.vertical, root.split);
    try std.testing.expectEqual(Split.horizontal, root.children[1].branch.split);
}

test "leafRect follows the tree before any arrange" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1600, .height = 1000 } };
    var a = testWindow();
    var b = testWindow();
    var c = testWindow();
    var float = testWindow();

    layout.insert(&a, null, null);
    try std.testing.expectEqual(layout.area, layout.leafRect(&a));

    layout.insert(&b, &a, null);
    layout.insert(&c, &b, null);
    defer testFree(&layout);

    try std.testing.expectEqual(geom.Rect{ .x = 0, .y = 0, .width = 800, .height = 1000 }, layout.leafRect(&a));
    try std.testing.expectEqual(geom.Rect{ .x = 800, .y = 0, .width = 800, .height = 500 }, layout.leafRect(&b));
    try std.testing.expectEqual(geom.Rect{ .x = 800, .y = 500, .width = 800, .height = 500 }, layout.leafRect(&c));
    try std.testing.expectEqual(geom.Rect.zero, layout.leafRect(&float));

    try std.testing.expectEqual(&c, layout.windowAt(.{ .x = 1200, .y = 900 }).?);
    try std.testing.expectEqual(&b, layout.windowAt(.{ .x = 1200, .y = 100 }).?);
    try std.testing.expectEqual(&a, layout.windowAt(.{ .x = 100, .y = 900 }).?);
}

test "removing re-orients unpinned splits, pinned ones stay" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1600, .height = 1000 } };
    var a = testWindow();
    var b = testWindow();
    var c = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    layout.insert(&c, &b, null);
    defer testFree(&layout);

    // [a | [b / c]] minus a: [b / c] now fills the wide area.
    layout.remove(&a);
    try std.testing.expectEqual(Split.vertical, layout.root.?.branch.split);

    // A toggled split is the user's choice and survives the next insert.
    try std.testing.expect(layout.toggleSplit(&b));
    try std.testing.expectEqual(Split.horizontal, layout.root.?.branch.split);
    layout.insert(&a, &c, null);
    try std.testing.expectEqual(Split.horizontal, layout.root.?.branch.split);
    try std.testing.expect(layout.root.?.branch.pinned);
}

test "a resize never flips a split" {
    rules.useDefaultConfig();

    const area: geom.Rect = .{ .x = 0, .y = 0, .width = 1600, .height = 1000 };
    var layout: Dwindle = .{};
    var a = testWindow();
    var b = testWindow();
    var c = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    layout.insert(&c, &b, null);
    defer testFree(&layout);
    layout.arrange(area, .{});

    const inner = layout.root.?.branch.children[1].branch;
    try std.testing.expectEqual(Split.horizontal, inner.split);

    // shrinking a makes [b / c] wider than tall, it stays stacked.
    layout.resize(&a, -500, 0);
    layout.arrange(area, .{});
    try std.testing.expectEqual(Split.horizontal, inner.split);
}

test "dropping beside a sibling on its own side changes nothing" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1000, .height = 500 } };
    var a = testWindow();
    var b = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    defer testFree(&layout);

    const root = layout.root.?.branch;
    try std.testing.expectEqual(&a, root.children[0].window);
    root.ratio = 0.7;

    // a is already left of b: b's left edge is a no-op, the others are not.
    const left: Zone = .{ .split = .vertical, .before = true };
    try std.testing.expect(layout.dropLanding(&a, &b, left) == null);
    try std.testing.expect(layout.dropLanding(&b, &a, .{ .split = .vertical, .before = false }) == null);
    try std.testing.expect(layout.dropLanding(&a, &b, .{ .split = .vertical, .before = false }) != null);

    layout.dropOnto(&a, &b, left);
    try std.testing.expectEqual(root, layout.root.?.branch);
    try std.testing.expectEqual(&a, root.children[0].window);
    try std.testing.expectEqual(@as(f32, 0.7), root.ratio);
}

test "dropLanding includes the space the dragged window leaves" {
    rules.useDefaultConfig();

    var layout: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1000, .height = 500 } };
    var a = testWindow();
    var b = testWindow();

    layout.insert(&a, null, null);
    layout.insert(&b, &a, null);
    defer testFree(&layout);

    // [a | b], a onto b's top: a becomes the full-width top row.
    const top: Zone = .{ .split = .horizontal, .before = true };
    const landing = layout.dropLanding(&a, &b, top).?;
    try std.testing.expectEqual(geom.Rect{ .x = 0, .y = 0, .width = 1000, .height = 250 }, landing);

    layout.dropOnto(&a, &b, top);
    try std.testing.expectEqual(landing, layout.leafRect(&a));
}

test "dropLanding matches dropOnto for every pair and zone" {
    rules.useDefaultConfig();

    const zones = [_]?Zone{
        null,
        .{ .split = .vertical, .before = true },
        .{ .split = .vertical, .before = false },
        .{ .split = .horizontal, .before = true },
        .{ .split = .horizontal, .before = false },
    };

    for ([_]usize{ 2, 3, 4, 5 }) |count| {
        for (0..count) |from| for (0..count) |to| for (zones) |zone| {
            if (from == to) continue;

            var layout: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1600, .height = 900 } };
            var windows: [5]Window = undefined;
            for (windows[0..count], 0..) |*w, i| {
                w.* = testWindow();
                layout.insert(w, if (i == 0) null else &windows[i - 1], null);
            }
            defer testFree(&layout);

            var before: [5]geom.Rect = undefined;
            for (windows[0..count], 0..) |*w, i| before[i] = layout.leafRect(w);

            const window = &windows[from];
            const target = &windows[to];
            const landing = layout.dropLanding(window, target, zone);
            layout.dropOnto(window, target, zone);

            if (landing) |rect| {
                try std.testing.expectEqual(rect, layout.leafRect(window));

                // A preview always means a visible change.
                var moved = false;
                for (windows[0..count], 0..) |*w, i| {
                    if (!before[i].eql(layout.leafRect(w))) moved = true;
                }
                try std.testing.expect(moved);
            } else {
                for (windows[0..count], 0..) |*w, i| {
                    try std.testing.expectEqual(before[i], layout.leafRect(w));
                }
            }
        };
    }
}

/// Puts a hand-built tree's leaf into `layout` (tests only).
fn attach(window: *Window, parent: ?*Branch, layout: *const Dwindle) void {
    window.tile = .{ .dwindle = .{ .parent = parent, .owner = layout } };
}

test "membership follows insert, swap, drop and remove, per layout" {
    rules.useDefaultConfig();

    var one: Dwindle = .{ .area = .{ .x = 0, .y = 0, .width = 1000, .height = 500 } };
    var two: Dwindle = .{ .area = one.area };
    var a = testWindow();
    var b = testWindow();
    var c = testWindow();

    one.insert(&a, null, null);
    one.insert(&b, &a, null);
    two.insert(&c, null, null);

    try std.testing.expect(one.contains(&a) and one.contains(&b) and !one.contains(&c));
    try std.testing.expect(two.contains(&c) and !two.contains(&a));

    // Operations across layouts are no-ops; within one, membership holds.
    one.swap(&a, &c);
    try std.testing.expect(one.contains(&a) and two.contains(&c));
    one.swap(&a, &b);
    one.dropOnto(&a, &b, .{ .split = .horizontal, .before = true });
    try std.testing.expect(one.contains(&a) and one.contains(&b));

    one.remove(&a);
    try std.testing.expect(!one.contains(&a) and a.tile == .none);
    one.remove(&c); // not a member: untouched
    try std.testing.expect(two.contains(&c));

    testFree(&one);
    testFree(&two);
}

const std = @import("std");

const geom = @import("../util/geom.zig");
const rules = @import("rules.zig");

const Window = @import("../Window.zig");
pub const Dwindle = @import("Dwindle.zig");

pub const Layout = union(enum) {
    dwindle: Dwindle,

    pub fn isEmpty(layout: *const Layout) bool {
        return switch (layout.*) {
            inline else => |*l| l.isEmpty(),
        };
    }

    pub fn contains(layout: *const Layout, window: *const Window) bool {
        return switch (layout.*) {
            inline else => |*l| l.contains(window),
        };
    }

    pub fn insert(layout: *Layout, window: *Window, near: ?*Window, cursor: ?geom.Point) void {
        switch (layout.*) {
            inline else => |*l| l.insert(window, near, cursor),
        }
    }

    pub fn remove(layout: *Layout, window: *Window) void {
        switch (layout.*) {
            inline else => |*l| l.remove(window),
        }
    }

    pub fn arrange(layout: *Layout, area_: geom.Rect, bar: geom.Edges) void {
        switch (layout.*) {
            inline else => |*l| l.arrange(area_, bar),
        }
    }

    pub fn eachWindow(
        layout: *const Layout,
        context: anytype,
        comptime visit: fn (@TypeOf(context), *Window) void,
    ) void {
        switch (layout.*) {
            inline else => |*l| l.eachWindow(context, visit),
        }
    }

    pub fn windowAt(layout: *Layout, point: geom.Point) ?*Window {
        return switch (layout.*) {
            inline else => |*l| l.windowAt(point),
        };
    }

    pub fn swap(layout: *Layout, a: *Window, b: *Window) void {
        switch (layout.*) {
            inline else => |*l| l.swap(a, b),
        }
    }

    pub fn area(layout: *const Layout) geom.Rect {
        return switch (layout.*) {
            inline else => |*l| l.area,
        };
    }

    pub fn toggleSplit(layout: *Layout, window: *Window) bool {
        return switch (layout.*) {
            inline else => |*l| if (@hasDecl(@TypeOf(l.*), "toggleSplit")) l.toggleSplit(window) else false,
        };
    }

    pub fn resize(layout: *Layout, window: *Window, dx: i32, dy: i32) void {
        switch (layout.*) {
            inline else => |*l| if (@hasDecl(@TypeOf(l.*), "resize")) l.resize(window, dx, dy),
        }
    }

    pub fn resizeEdge(layout: *Layout, window: *Window, dx: i32, dy: i32, edges: rules.Edges) void {
        switch (layout.*) {
            inline else => |*l| if (@hasDecl(@TypeOf(l.*), "resizeEdge")) l.resizeEdge(window, dx, dy, edges),
        }
    }

    pub fn escapeDirection(layout: *Layout, window: *Window, blocked: geom.Edges) ?geom.Direction {
        return switch (layout.*) {
            inline else => |*l| if (@hasDecl(@TypeOf(l.*), "escapeDirection")) l.escapeDirection(window, blocked) else null,
        };
    }

    pub fn planDrop(layout: *Layout, window: *Window, point: geom.Point) ?Drop {
        return switch (layout.*) {
            inline else => |*l, tag| if (@hasDecl(@TypeOf(l.*), "planDrop"))
                if (l.planDrop(window, point)) |d| @unionInit(Drop, @tagName(tag), d) else null
            else
                null,
        };
    }

    pub fn drop(layout: *Layout, window: *Window, plan: Drop) void {
        switch (layout.*) {
            inline else => |*l, tag| if (@hasDecl(@TypeOf(l.*), "drop")) {
                const DropTag = @typeInfo(Drop).@"union".tag_type.?;
                if (plan == @field(DropTag, @tagName(tag))) l.drop(window, @field(plan, @tagName(tag)));
            },
        }
    }

    pub fn clipsAtRest(layout: *const Layout) bool {
        return switch (layout.*) {
            inline else => |*l| if (@hasDecl(@TypeOf(l.*), "clipsAtRest")) l.clipsAtRest() else false,
        };
    }
};

pub const Tile = union(enum) {
    none,
    dwindle: Dwindle.Leaf,
};

pub const Drop = union(enum) {
    dwindle: Dwindle.Drop,

    /// Where the window would land, in layout coordinates.
    pub fn landing(plan: Drop) geom.Rect {
        return switch (plan) {
            inline else => |d| d.landing,
        };
    }

    pub fn target(plan: Drop) *Window {
        return switch (plan) {
            inline else => |d| d.target,
        };
    }
};

test "a dwindle layout forwards the core calls" {
    rules.useDefaultConfig();

    var layout: Layout = .{ .dwindle = .{} };
    var a: Window = undefined;
    a.tile = .none;
    a.slot = geom.Rect.zero;

    try std.testing.expect(layout.isEmpty());
    layout.insert(&a, null, null);
    try std.testing.expect(layout.contains(&a));
    try std.testing.expect(!layout.clipsAtRest());
    try std.testing.expect(!layout.toggleSplit(&a)); // a lone root has no split
    layout.remove(&a);
    try std.testing.expect(layout.isEmpty());
    try std.testing.expect(!layout.contains(&a));
}

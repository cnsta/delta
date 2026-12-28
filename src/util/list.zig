const std = @import("std");
const wl = @import("wayland").client.wl;

pub fn SafeIterator(comptime T: type, comptime field: @TypeOf(.enum_literal)) type {
    return struct {
        const Self = @This();

        head: *const wl.list.Link,
        next_link: *wl.list.Link,

        pub fn next(it: *Self) ?*T {
            const current = it.next_link;
            if (current == it.head) return null;

            // read before yielding, `current` may be freed by the caller.
            it.next_link = current.next orelse return null;

            return @fieldParentPtr(@tagName(field), current);
        }
    };
}

pub fn safeIterator(
    comptime T: type,
    comptime field: @TypeOf(.enum_literal),
    head: *wl.list.Head(T, field),
) SafeIterator(T, field) {
    return .{
        .head = &head.link,
        .next_link = head.link.next.?,
    };
}

pub fn RoundIterator(comptime T: type, comptime field: @TypeOf(.enum_literal), comptime mark: []const u8) type {
    return struct {
        head: *wl.list.Head(T, field),
        round: u64,
        it: SafeIterator(T, field),
        found: bool = false,

        pub fn next(r: *@This()) ?*T {
            while (true) {
                while (r.it.next()) |item| {
                    if (@field(item, mark) == r.round) continue;
                    @field(item, mark) = r.round;
                    r.found = true;
                    return item;
                }
                if (!r.found) return null;
                r.found = false;
                r.it = safeIterator(T, field, r.head);
            }
        }
    };
}

pub fn roundIterator(
    comptime T: type,
    comptime field: @TypeOf(.enum_literal),
    comptime mark: []const u8,
    head: *wl.list.Head(T, field),
    round: u64,
) RoundIterator(T, field, mark) {
    return .{ .head = head, .round = round, .it = safeIterator(T, field, head) };
}

test "roundIterator: everything once, though visits move items to the end" {
    const Item = struct {
        link: wl.list.Link = undefined,
        seen: u64 = 0,
        visits: u32 = 0,
    };
    var head: wl.list.Head(Item, .link) = undefined;
    head.init();
    var items: [6]Item = @splat(.{});
    for (&items) |*item| head.append(item);

    // Visiting the first raises the second: a plain iterator stops there.
    var plain = safeIterator(Item, .link, &head);
    var n: usize = 0;
    while (plain.next()) |item| : (n += 1) {
        if (item == &items[0]) raise(Item, &head, &items[1]);
    }
    try std.testing.expectEqual(2, n);

    for (1..4) |round| {
        var it = roundIterator(Item, .link, "seen", &head, round);
        while (it.next()) |item| {
            item.visits += 1;
            const i = (@intFromPtr(item) - @intFromPtr(&items)) / @sizeOf(Item);
            raise(Item, &head, &items[(i + 1) % items.len]);
            raise(Item, &head, &items[(i * 5) % items.len]);
        }
        for (items) |item| try std.testing.expectEqual(round, item.visits);
    }
}

fn raise(comptime T: type, head: *wl.list.Head(T, .link), item: *T) void {
    item.link.remove();
    head.append(item);
}

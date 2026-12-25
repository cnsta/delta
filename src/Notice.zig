const std = @import("std");
const wayland = @import("wayland");

const posix = std.posix;
const river = wayland.client.river;
const wl = wayland.client.wl;
const wp = wayland.client.wp;

const wm = &@import("Delta.zig").instance;
const animation = @import("util/animation.zig");
const color = @import("util/color.zig");
const font = @import("util/font.zig");
const geom = @import("util/geom.zig");
const Config = @import("Config.zig");
const Window = @import("Window.zig");

const Notice = @This();

const log = std.log.scoped(.window);

surface: *wl.Surface,
viewport: *wp.Viewport,
decoration: *river.DecorationV1,

text: Text = .{},
alpha: animation.Fade = .{ .settled = 0 },
expires: i64 = 0,

canvas: ?Canvas = null,
offset: ?geom.Point = null,
applied: ?Look = null,
starved: bool = false,

const Look = struct {
    text: Text,
    size: geom.Size,
    font_scale: i32,
    output_scale: i32,
    alpha: u8,
    background: u24,
    foreground: u24,
};

pub fn create(window: *Window) ?*Notice {
    const compositor = wm.compositor orelse return null;
    const viewporter = wm.viewporter orelse return null;
    if (wm.shm == null) return null;

    const surface = compositor.createSurface() catch {
        log.err("cannot create a notice surface", .{});
        return null;
    };

    const viewport = viewporter.getViewport(surface) catch {
        log.err("cannot create a notice viewport", .{});
        surface.destroy();
        return null;
    };

    const decoration = window.obj.getDecorationAbove(surface) catch {
        log.err("cannot create a notice decoration", .{});
        viewport.destroy();
        surface.destroy();
        return null;
    };

    const empty = compositor.createRegion() catch {
        log.err("cannot create an empty region", .{});
        decoration.destroy();
        viewport.destroy();
        surface.destroy();
        return null;
    };
    defer empty.destroy();
    surface.setInputRegion(empty);

    const notice = wm.gpa.create(Notice) catch {
        log.err("out of memory for a notice", .{});
        decoration.destroy();
        viewport.destroy();
        surface.destroy();
        return null;
    };
    notice.* = .{ .surface = surface, .viewport = viewport, .decoration = decoration };
    return notice;
}

pub fn destroy(notice: *Notice) void {
    notice.decoration.destroy();
    notice.viewport.destroy();
    notice.surface.destroy();
    if (notice.canvas) |*canvas| canvas.deinit();
    wm.gpa.destroy(notice);
}

pub fn draw(notice: *Notice, content: geom.Size, output_scale: i32, alpha: f32, flash: f32) void {
    const config = &wm.config.notice;
    const text = notice.text.fit(maxChars(content, config.scale));
    if (text.len == 0) return notice.hide();

    const look: Look = .{
        .text = text,
        .size = labelSize(text.len, config.scale),
        .font_scale = config.scale,
        .output_scale = @max(1, output_scale),
        .alpha = @intFromFloat(@round(std.math.clamp(alpha, 0, 1) * 255)),
        .background = color.toHex(color.flash(color.hex(wm.config.noticeColor()), flash)),
        .foreground = wm.config.noticeTextColor(),
    };

    const offset = place(config.position, content, look.size);
    if (notice.offset == null or !notice.offset.?.eql(offset)) {
        notice.decoration.setOffset(offset.x, offset.y);
        notice.offset = offset;
    }

    if (notice.applied) |applied| {
        if (std.meta.eql(applied, look)) return;
    }

    const pixels: geom.Size = .{
        .width = look.size.width * look.output_scale,
        .height = look.size.height * look.output_scale,
    };
    if (notice.canvas) |*canvas| {
        if (!canvas.size.eql(pixels)) {
            canvas.deinit();
            notice.canvas = null;
        }
    }
    if (notice.canvas == null) {
        notice.canvas = Canvas.init(wm.shm orelse return, pixels) catch |err| {
            log.err("cannot allocate a notice buffer: {t}", .{err});
            return;
        };
        notice.canvas.?.listen(notice);
    }

    const canvas = &notice.canvas.?;
    const slot = canvas.free() orelse {
        notice.starved = true;
        return;
    };
    notice.starved = false;

    paint(canvas.pixels(slot), pixels, look);

    canvas.busy[slot] = true;
    notice.viewport.setDestination(look.size.width, look.size.height);
    notice.surface.attach(canvas.buffers[slot], 0, 0);
    notice.surface.damageBuffer(0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
    notice.decoration.syncNextCommit();
    notice.surface.commit();
    notice.applied = look;
}

/// For a window too small to hold any of it.
fn hide(notice: *Notice) void {
    notice.starved = false;
    if (notice.applied == null) return;
    notice.surface.attach(null, 0, 0);
    notice.decoration.syncNextCommit();
    notice.surface.commit();
    notice.applied = null;
}

fn bufferListener(buffer: *wl.Buffer, event: wl.Buffer.Event, notice: *Notice) void {
    switch (event) {
        .release => {
            const canvas = if (notice.canvas) |*c| c else return;
            for (canvas.buffers, 0..) |b, i| {
                if (b == buffer) canvas.busy[i] = false;
            }
            if (notice.starved) wm.dirty = true;
        },
    }
}

/// Three equally sized shm buffers in one pool.
const Canvas = struct {
    size: geom.Size,
    memory: []align(std.heap.page_size_min) u8,
    buffers: [slots]*wl.Buffer,
    busy: [slots]bool = @splat(false),

    const slots = 3;

    fn init(shm: *wl.Shm, size: geom.Size) !Canvas {
        const stride = size.width * 4;
        const slot_bytes = stride * size.height;
        const total: usize = @intCast(slot_bytes * slots);

        const fd = try posix.memfd_create("delta-notice", std.os.linux.MFD.CLOEXEC);
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, @intCast(total)) != 0) return error.TruncateFailed;

        const memory = try posix.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer posix.munmap(memory);

        const pool = try shm.createPool(fd, @intCast(total));
        defer pool.destroy();

        var buffers: [slots]*wl.Buffer = undefined;
        var made: usize = 0;
        errdefer for (buffers[0..made]) |buffer| buffer.destroy();
        while (made < slots) : (made += 1) {
            const at: i32 = @intCast(made);
            buffers[made] = try pool.createBuffer(at * slot_bytes, size.width, size.height, stride, .argb8888);
        }

        return .{ .size = size, .memory = memory, .buffers = buffers };
    }

    fn deinit(canvas: *Canvas) void {
        for (canvas.buffers) |buffer| buffer.destroy();
        posix.munmap(canvas.memory);
        canvas.* = undefined;
    }

    fn listen(canvas: *Canvas, notice: *Notice) void {
        for (canvas.buffers) |buffer| buffer.setListener(*Notice, bufferListener, notice);
    }

    fn free(canvas: *const Canvas) ?usize {
        return std.mem.indexOfScalar(bool, &canvas.busy, false);
    }

    fn pixels(canvas: *Canvas, slot: usize) []u32 {
        const words = std.mem.bytesAsSlice(u32, canvas.memory);
        const count: usize = @intCast(canvas.size.width * canvas.size.height);
        return words[slot * count ..][0..count];
    }
};

pub const Text = struct {
    buf: [capacity]u8 = @splat(0),
    len: usize = 0,

    pub const capacity = 64;

    pub fn from(raw: []const u8) Text {
        var text: Text = .{};
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);

        for (trimmed) |byte| {
            if (byte & 0xc0 == 0x80) continue;
            if (text.len == capacity) return text.cut(capacity);

            text.buf[text.len] = if (std.ascii.isWhitespace(byte))
                ' '
            else if (std.ascii.isPrint(byte))
                byte
            else
                '?';
            text.len += 1;
        }
        return text;
    }

    pub fn slice(text: *const Text) []const u8 {
        return text.buf[0..text.len];
    }

    pub fn fit(text: Text, chars: usize) Text {
        return if (text.len <= chars) text else text.cut(chars);
    }

    fn cut(text: Text, chars: usize) Text {
        if (chars <= dots.len) return .{};
        var short: Text = .{ .len = chars };
        const kept = chars - dots.len;
        @memcpy(short.buf[0..kept], text.buf[0..kept]);
        @memcpy(short.buf[kept..chars], dots);
        return short;
    }

    const dots = "...";
};

const pad_x = 6;
const pad_y = 3;
const advance = font.width + 1;

fn labelSize(chars: usize, scale: i32) geom.Size {
    const count: i32 = @intCast(chars);
    return .{
        .width = (count * advance - 1 + 2 * pad_x) * scale,
        .height = (font.height + 2 * pad_y) * scale,
    };
}

fn maxChars(content: geom.Size, scale: i32) usize {
    if (content.height < labelSize(1, scale).height) return 0;
    const room = @divTrunc(content.width, scale) - 2 * pad_x + 1;
    return @intCast(@max(0, @divTrunc(room, advance)));
}

fn place(position: Config.Notice.Position, content: geom.Size, label: geom.Size) geom.Point {
    const right = content.width - label.width;
    const bottom = content.height - label.height;
    return switch (position) {
        .top_left => .{ .x = 0, .y = 0 },
        .top_right => .{ .x = right, .y = 0 },
        .bottom_left => .{ .x = 0, .y = bottom },
        .bottom_right => .{ .x = right, .y = bottom },
    };
}

fn paint(pixels: []u32, size: geom.Size, look: Look) void {
    @memset(pixels, premultiplied(look.background, look.alpha));

    const ink = premultiplied(look.foreground, look.alpha);
    const dot: usize = @intCast(look.font_scale * look.output_scale);
    const stride: usize = @intCast(size.width);

    for (look.text.slice(), 0..) |ch, i| {
        const glyph = font.glyph(ch) orelse continue;
        const left = (pad_x + i * advance) * dot;
        for (0..font.height) |row| {
            for (0..font.width) |col| {
                if (!font.pixel(glyph, col, row)) continue;
                for (0..dot) |dy| {
                    const y = (pad_y + row) * dot + dy;
                    @memset(pixels[y * stride + left + col * dot ..][0..dot], ink);
                }
            }
        }
    }
}

fn premultiplied(rgb: u24, alpha: u8) u32 {
    const a: u32 = alpha;
    const r = (@as(u32, rgb >> 16) * a + 127) / 255;
    const g = (@as(u32, (rgb >> 8) & 0xff) * a + 127) / 255;
    const b = (@as(u32, rgb & 0xff) * a + 127) / 255;
    return a << 24 | r << 16 | g << 8 | b;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "text keeps ASCII and replaces what the font lacks" {
    try expectEqualStrings("Copied text", Text.from("Copied text").slice());
    try expectEqualStrings("a b c", Text.from("  a\tb\nc\n").slice());
    try expectEqualStrings("bl?b?r ?", Text.from("bl\u{e5}b\u{e4}r \u{1f600}").slice());
    try expectEqualStrings("?x", Text.from("\x1bx").slice());
    try expectEqual(@as(usize, 0), Text.from(" \n").len);
}

test "long text is cut with dots" {
    const long: [100]u8 = @splat('x');
    const text = Text.from(&long);
    try expectEqual(@as(usize, Text.capacity), text.len);
    try expect(std.mem.endsWith(u8, text.slice(), "x..."));

    const exact: [Text.capacity]u8 = @splat('x');
    try expect(std.mem.endsWith(u8, Text.from(&exact).slice(), "xxxx"));

    try expectEqualStrings("Copi...", Text.from("Copied text").fit(7).slice());
    try expectEqualStrings("Copied text", Text.from("Copied text").fit(11).slice());
    try expectEqual(@as(usize, 0), Text.from("Copied text").fit(3).len);
}

test "the label fits every window it is drawn on" {
    for ([_]i32{ 1, 2, 4 }) |scale| {
        var width: i32 = 1;
        while (width < 700) : (width += 1) {
            const content: geom.Size = .{ .width = width, .height = 200 };
            const chars = maxChars(content, scale);
            if (chars > 0) try expect(labelSize(chars, scale).width <= width);
            try expect(labelSize(chars + 1, scale).width > width);
        }
        try expectEqual(@as(usize, 0), maxChars(.{ .width = 700, .height = 17 * scale - 1 }, scale));
    }
}

test "each position is flush with its corner" {
    const content: geom.Size = .{ .width = 300, .height = 200 };
    const label: geom.Size = .{ .width = 100, .height = 17 };
    try expectEqual(geom.Point{ .x = 0, .y = 0 }, place(.top_left, content, label));
    try expectEqual(geom.Point{ .x = 200, .y = 0 }, place(.top_right, content, label));
    try expectEqual(geom.Point{ .x = 0, .y = 183 }, place(.bottom_left, content, label));
    try expectEqual(geom.Point{ .x = 200, .y = 183 }, place(.bottom_right, content, label));
}

test "painting stays in bounds and premultiplies" {
    const look: Look = .{
        .text = Text.from("Wg~"),
        .size = labelSize(3, 2),
        .font_scale = 2,
        .output_scale = 2,
        .alpha = 128,
        .background = 0xff0000,
        .foreground = 0xffffff,
    };
    const size: geom.Size = .{ .width = look.size.width * 2, .height = look.size.height * 2 };
    const pixels = try std.testing.allocator.alloc(u32, @intCast(size.width * size.height));
    defer std.testing.allocator.free(pixels);
    paint(pixels, size, look);

    try expectEqual(@as(u32, 0x80800000), pixels[0]);
    try expectEqual(@as(u32, 0x80800000), pixels[pixels.len - 1]);
    try expect(std.mem.indexOfScalar(u32, pixels, 0x80808080) != null);
    try expectEqual(@as(u32, 0), premultiplied(0xffffff, 0));
    try expectEqual(@as(u32, 0xff4c7a5d), premultiplied(0x4c7a5d, 255));
}

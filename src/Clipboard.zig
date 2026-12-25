const std = @import("std");
const wayland = @import("wayland");

const ext = wayland.client.ext;
const wl = wayland.client.wl;

const wm = &@import("Delta.zig").instance;
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");

const Clipboard = @This();

const log = std.log.scoped(.seat);

wl_seat: ?*wl.Seat = null,
device: ?*ext.DataControlDeviceV1 = null,

offer: ?*ext.DataControlOfferV1 = null,
types: Types = .{},

primed: bool = false,
last: ?struct { kind: Kind, at: i64 } = null,

const wl_seat_version = 5;

const takeover_ms = 500;

pub const Kind = enum {
    text,
    url,
    urls,
    image,
    files,
    other,

    pub fn message(kind: Kind) []const u8 {
        return switch (kind) {
            .text => "Copied text",
            .url => "Copied URL",
            .urls => "Copied URLs",
            .image => "Copied image",
            .files => "Copied files",
            .other => "Copied",
        };
    }
};

const Types = struct {
    files: bool = false,
    plain: bool = false,
    image: bool = false,
    text: bool = false,
    secret: bool = false,
    readable: ?Readable = null,

    const Readable = enum(u2) { utf8_string, plain, plain_utf8 };

    fn add(types: *Types, mime: []const u8) void {
        if (std.mem.eql(u8, mime, "x-kde-passwordManagerHint")) types.secret = true;

        const readable: ?Readable = if (std.mem.eql(u8, mime, "text/plain;charset=utf-8"))
            .plain_utf8
        else if (std.mem.eql(u8, mime, "text/plain"))
            .plain
        else if (std.mem.eql(u8, mime, "UTF8_STRING"))
            .utf8_string
        else
            null;
        if (readable) |new| {
            if (types.readable == null or @backingInt(new) > @backingInt(types.readable.?)) types.readable = new;
        }

        if (std.ascii.startsWithIgnoreCase(mime, "text/uri-list")) {
            types.files = true;
        } else if (std.ascii.startsWithIgnoreCase(mime, "text/plain") or
            std.mem.eql(u8, mime, "UTF8_STRING") or std.mem.eql(u8, mime, "STRING"))
        {
            types.plain = true;
        } else if (std.ascii.startsWithIgnoreCase(mime, "image/")) {
            types.image = true;
        } else if (std.ascii.startsWithIgnoreCase(mime, "text/")) {
            types.text = true;
        }
    }

    fn readAs(types: Types) ?[*:0]const u8 {
        if (types.secret or types.kind() != .text) return null;
        return switch (types.readable orelse return null) {
            .plain_utf8 => "text/plain;charset=utf-8",
            .plain => "text/plain",
            .utf8_string => "UTF8_STRING",
        };
    }

    fn kind(types: Types) Kind {
        if (types.files) return .files;
        if (types.plain) return .text;
        if (types.image) return .image;
        if (types.text) return .text;
        return .other;
    }
};

pub fn init(clipboard: *Clipboard, seat: *Seat, seat_name: u32) void {
    const manager = wm.data_control orelse return;
    if (clipboard.device != null) return;

    const wl_seat = wm.registry.bind(seat_name, wl.Seat, wl_seat_version) catch {
        log.err("cannot bind a wl_seat", .{});
        return;
    };
    const device = manager.getDataDevice(wl_seat) catch {
        log.err("cannot watch the clipboard", .{});
        wl_seat.release();
        return;
    };
    device.setListener(*Seat, listener, seat);

    clipboard.wl_seat = wl_seat;
    clipboard.device = device;
}

pub fn deinit(clipboard: *Clipboard) void {
    clipboard.dropOffer();
    if (clipboard.device) |device| device.destroy();
    if (clipboard.wl_seat) |wl_seat| wl_seat.release();
    clipboard.* = .{};
}

fn dropOffer(clipboard: *Clipboard) void {
    if (clipboard.offer) |offer| offer.destroy();
    clipboard.offer = null;
    clipboard.types = .{};
}

fn listener(
    device: *ext.DataControlDeviceV1,
    event: ext.DataControlDeviceV1.Event,
    seat: *Seat,
) void {
    const clipboard = &seat.clipboard;
    switch (event) {
        .data_offer => |args| {
            clipboard.dropOffer();
            clipboard.offer = args.id;
            args.id.setListener(*Clipboard, offerListener, clipboard);
        },
        .selection => |args| {
            defer clipboard.dropOffer();
            const kind: ?Kind = if (args.id != null) clipboard.types.kind() else null;
            if (clipboard.copied(kind, wm.millis())) seat.noteCopy(kind.?);
        },
        .primary_selection => clipboard.dropOffer(),
        .finished => {
            clipboard.dropOffer();
            device.destroy();
            clipboard.device = null;
        },
    }
}

pub fn check(clipboard: *Clipboard, window: *Window) bool {
    if (!wm.config.notice.detect_urls) return false;
    const offer = clipboard.offer orelse return false;
    const mime = clipboard.types.readAs() orelse return false;
    return wm.clipboard_read.start(offer, mime, window);
}

fn offerListener(_: *ext.DataControlOfferV1, event: ext.DataControlOfferV1.Event, clipboard: *Clipboard) void {
    switch (event) {
        .offer => |args| clipboard.types.add(std.mem.span(args.mime_type)),
    }
}

/// Whether a new selection (null = cleared) is a copy worth confirming.
fn copied(clipboard: *Clipboard, kind: ?Kind, now: i64) bool {
    const primed = clipboard.primed;
    clipboard.primed = true;

    const new = kind orelse return false;
    if (!primed) return false;

    if (clipboard.last) |last| {
        if (last.kind == new and now - last.at < takeover_ms) return false;
    }
    clipboard.last = .{ .kind = new, .at = now };
    return true;
}

fn kindOf(mimes: []const []const u8) Kind {
    var types: Types = .{};
    for (mimes) |mime| types.add(mime);
    return types.kind();
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the offered types name what was copied" {
    try expectEqual(Kind.text, kindOf(&.{ "text/plain;charset=utf-8", "UTF8_STRING" }));
    try expectEqual(Kind.text, kindOf(&.{"text/html"}));
    try expectEqual(Kind.image, kindOf(&.{ "text/html", "image/png" }));
    try expectEqual(Kind.text, kindOf(&.{ "image/png", "text/plain" }));
    try expectEqual(Kind.files, kindOf(&.{ "text/plain", "text/uri-list" }));
    try expectEqual(Kind.other, kindOf(&.{"application/x-thing"}));
    try expectEqual(Kind.other, kindOf(&.{}));
}

fn readAsOf(mimes: []const []const u8) ?[]const u8 {
    var types: Types = .{};
    for (mimes) |mime| types.add(mime);
    return std.mem.span(types.readAs() orelse return null);
}

test "only plain, unmarked text is read" {
    try std.testing.expectEqualStrings(
        "text/plain;charset=utf-8",
        readAsOf(&.{ "UTF8_STRING", "text/plain;charset=utf-8", "text/plain" }).?,
    );
    try std.testing.expectEqualStrings("UTF8_STRING", readAsOf(&.{ "STRING", "UTF8_STRING" }).?);
    try expect(readAsOf(&.{ "text/plain", "x-kde-passwordManagerHint" }) == null);
    try expect(readAsOf(&.{ "text/plain", "text/uri-list" }) == null);
    try expect(readAsOf(&.{"text/html"}) == null);
    try expect(readAsOf(&.{"image/png"}) == null);
}

test "the startup selection and a cleared clipboard are not copies" {
    var clipboard: Clipboard = .{};
    try expect(!clipboard.copied(.text, 0));
    try expect(!clipboard.copied(null, 1000));
    try expect(clipboard.copied(.text, 2000));

    var empty: Clipboard = .{};
    try expect(!empty.copied(null, 0));
    try expect(empty.copied(.text, 1));
}

test "a clipboard manager taking over is not a second copy" {
    var clipboard: Clipboard = .{ .primed = true };
    try expect(clipboard.copied(.text, 1000));
    try expect(!clipboard.copied(.text, 1020));
    try expect(clipboard.copied(.image, 1100));
    try expect(clipboard.copied(.image, 1600));
}

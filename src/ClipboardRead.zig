const std = @import("std");
const wayland = @import("wayland");

const posix = std.posix;
const linux = std.os.linux;
const ext = wayland.client.ext;

const wm = &@import("Delta.zig").instance;
const syscall = @import("util/syscall.zig");
const Clipboard = @import("Clipboard.zig");
const Window = @import("Window.zig");

const ClipboardRead = @This();

const log = std.log.scoped(.seat);

fd: posix.fd_t = -1,
window: ?*Window = null,
answered: bool = true,
started: i64 = 0,

buf: [capacity]u8 = undefined,
len: usize = 0,
drained: usize = 0,

const capacity = 4096;
const answer_ms = 150;
const drain_ms = 2000;
const drain_max = 16 * 1024 * 1024;

pub fn start(read: *ClipboardRead, offer: *ext.DataControlOfferV1, mime: [*:0]const u8, window: *Window) bool {
    read.close();

    var fds: [2]posix.fd_t = undefined;
    if (syscall.failed(linux.pipe2(&fds, .{ .CLOEXEC = true }))) {
        log.warn("cannot open a pipe to check copied text", .{});
        return false;
    }
    defer _ = std.c.close(fds[1]);

    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (syscall.failed(linux.fcntl(fds[0], linux.F.SETFL, nonblock))) {
        _ = std.c.close(fds[0]);
        return false;
    }

    offer.receive(mime, fds[1]);
    read.begin(fds[0], window, wm.millis());
    return true;
}

fn begin(read: *ClipboardRead, fd: posix.fd_t, window: ?*Window, now: i64) void {
    read.fd = fd;
    read.window = window;
    read.answered = false;
    read.started = now;
    read.len = 0;
    read.drained = 0;
}

pub fn close(read: *ClipboardRead) void {
    if (read.fd >= 0) _ = std.c.close(read.fd);
    read.fd = -1;
    read.window = null;
    read.answered = true;
    read.wipe();
}

pub fn forgetWindow(read: *ClipboardRead, window: *Window) void {
    if (read.window == window) read.window = null;
}

pub fn deadline(read: *const ClipboardRead) ?i64 {
    if (read.fd < 0) return null;
    return read.started + @as(i64, if (read.answered) drain_ms else answer_ms);
}

pub fn readable(read: *ClipboardRead) void {
    const window = read.window;
    if (read.pump()) |kind| show(window, kind);
}

pub fn tick(read: *ClipboardRead, now: i64) void {
    const window = read.window;
    if (read.expire(now)) |kind| show(window, kind);
}

fn show(target: ?*Window, kind: Clipboard.Kind) void {
    const window = target orelse return;
    if (!wm.config.notice.copy or wm.locked) return;
    _ = window.showNotice(.from(kind.message()));
}

fn pump(read: *ClipboardRead) ?Clipboard.Kind {
    var answer: ?Clipboard.Kind = null;

    for (0..32) |_| {
        if (read.fd < 0) break;

        var scrap: [capacity]u8 = undefined;
        const into: []u8 = if (read.answered) &scrap else read.buf[read.len..];
        const n = posix.read(read.fd, into) catch |err| switch (err) {
            error.WouldBlock => break,
            else => 0,
        };

        if (n == 0) {
            if (!read.answered) answer = read.settle(classify(read.buf[0..read.len]));
            read.close();
            break;
        }

        if (read.answered) {
            std.crypto.secureZero(u8, scrap[0..n]);
            read.drained += n;
            if (read.drained > drain_max) read.close();
            continue;
        }

        read.len += n;
        if (read.len == capacity) {
            // More than fits: judge the whole lines.
            const end = std.mem.lastIndexOfScalar(u8, &read.buf, '\n') orelse 0;
            answer = read.settle(classify(read.buf[0..end]));
        }
    }
    return answer;
}

fn expire(read: *ClipboardRead, now: i64) ?Clipboard.Kind {
    if (now < read.deadline() orelse return null) return null;
    if (!read.answered) return read.settle(.text);
    read.close();
    return null;
}

fn settle(read: *ClipboardRead, kind: Clipboard.Kind) Clipboard.Kind {
    read.answered = true;
    read.window = null;
    read.wipe();
    return kind;
}

fn wipe(read: *ClipboardRead) void {
    std.crypto.secureZero(u8, read.buf[0..read.len]);
    read.len = 0;
}

fn classify(text: []const u8) Clipboard.Kind {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (line.len == 0) continue;
        if (!isUrl(line)) return .text;
        count += 1;
    }
    return switch (count) {
        0 => .text,
        1 => .url,
        else => .urls,
    };
}

fn isUrl(line: []const u8) bool {
    const rest = for ([_][]const u8{ "https://", "http://", "ftp://", "file://" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(line, scheme)) break line[scheme.len..];
    } else return false;

    for (rest) |byte| {
        if (std.ascii.isWhitespace(byte) or std.ascii.isControl(byte)) return false;
    }
    return rest.len > 0;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Kind = Clipboard.Kind;

test "only text that is nothing but addresses is a URL" {
    try expectEqual(Kind.url, classify("https://cnst.dev/a?b=c#d"));
    try expectEqual(Kind.url, classify("  HTTP://example.org\r\n"));
    try expectEqual(Kind.url, classify("file:///etc/hosts"));
    try expectEqual(Kind.urls, classify("https://a.example\nhttps://b.example\n"));

    try expectEqual(Kind.text, classify(""));
    try expectEqual(Kind.text, classify("https://"));
    try expectEqual(Kind.text, classify("example.org"));
    try expectEqual(Kind.text, classify("see https://a.example"));
    try expectEqual(Kind.text, classify("https://a.example is nice"));
    try expectEqual(Kind.text, classify("[a](https://a.example)"));
    try expectEqual(Kind.text, classify("https://a.example\nand more"));
}

fn testPipe(read: *ClipboardRead) !posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (syscall.failed(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true }))) return error.PipeFailed;
    read.begin(fds[0], null, 1000);
    return fds[1];
}

test "a read answers at the end of the text and wipes it" {
    var read: ClipboardRead = .{};
    const writer = try testPipe(&read);
    try expectEqual(@as(?Kind, null), read.pump());

    _ = linux.write(writer, "https://a.", 10);
    try expectEqual(@as(?Kind, null), read.pump());
    _ = linux.write(writer, "example", 7);
    _ = std.c.close(writer);
    try expectEqual(@as(?Kind, .url), read.pump());

    try expectEqual(@as(posix.fd_t, -1), read.fd);
    try expectEqual(@as(?i64, null), read.deadline());
    for (read.buf[0..17]) |byte| try expectEqual(@as(u8, 0), byte);
}

test "a silent app counts as text, once, and is let go later" {
    var read: ClipboardRead = .{};
    const writer = try testPipe(&read);
    defer _ = std.c.close(writer);

    try expectEqual(@as(?Kind, null), read.expire(1000 + answer_ms - 1));
    try expectEqual(@as(?Kind, .text), read.expire(1000 + answer_ms));
    try expectEqual(@as(?i64, 1000 + drain_ms), read.deadline());

    _ = linux.write(writer, "https://late.example", 20);
    try expectEqual(@as(?Kind, null), read.pump());
    try expectEqual(@as(?Kind, null), read.expire(1000 + drain_ms));
    try expectEqual(@as(posix.fd_t, -1), read.fd);
}

test "a long text is judged by its start and drained" {
    for ([_]struct { []const u8, Kind }{
        .{ "https://a.example/page\n", .urls },
        .{ "lorem ipsum ", .text },
        .{ "https://endless.example/", .text },
    }) |case| {
        var read: ClipboardRead = .{};
        const writer = try testPipe(&read);

        var long: [3 * capacity]u8 = undefined;
        for (&long, 0..) |*byte, i| byte.* = case[0][i % case[0].len];
        try expectEqual(long.len, linux.write(writer, &long, long.len));

        try expectEqual(@as(?Kind, case[1]), read.pump());
        try expect(read.fd >= 0);
        try expectEqual(@as(usize, 2 * capacity), read.drained);

        _ = std.c.close(writer);
        try expectEqual(@as(?Kind, null), read.pump());
        try expectEqual(@as(posix.fd_t, -1), read.fd);
    }
}

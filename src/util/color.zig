const std = @import("std");

pub const Color = struct {
    r: u32,
    g: u32,
    b: u32,
    a: u32,
};

/// Opaque color from the usual 8-bit components.
pub fn rgb(r: u8, g: u8, b: u8) Color {
    return .{
        .r = widen(r),
        .g = widen(g),
        .b = widen(b),
        .a = std.math.maxInt(u32),
    };
}

/// Opaque color from a packed 0xRRGGBB value, which is how a config writes one.
pub fn hex(value: u24) Color {
    return rgb(
        @truncate(value >> 16),
        @truncate(value >> 8),
        @truncate(value),
    );
}

/// Translucent color.
pub fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
    return .{
        .r = widen(premultiply(r, a)),
        .g = widen(premultiply(g, a)),
        .b = widen(premultiply(b, a)),
        .a = widen(a),
    };
}

fn widen(v: u8) u32 {
    return @as(u32, v) * 0x01010101;
}

/// Interpolates between two colors. `t` is clamped to [0, 1] first, so an
/// overshoot curve's out-of-range values can't over/underflow the mix.
pub fn lerp(from: Color, to: Color, t: f32) Color {
    const clamped = std.math.clamp(t, 0, 1);
    return .{
        .r = mix(from.r, to.r, clamped),
        .g = mix(from.g, to.g, clamped),
        .b = mix(from.b, to.b, clamped),
        .a = mix(from.a, to.a, clamped),
    };
}

pub fn contrasting(background: u24) u24 {
    return if (luminance(background) > 0.179) 0x000000 else 0xffffff;
}

pub fn flash(c: Color, amount: f32) Color {
    const target: u24 = if (luminance(toHex(c)) > 0.6) 0x000000 else 0xffffff;
    return lerp(c, hex(target), std.math.clamp(amount, 0, 1) * flash_strength);
}

const flash_strength = 0.45;

pub fn toHex(c: Color) u24 {
    return @intCast((c.r >> 24) << 16 | (c.g >> 24) << 8 | c.b >> 24);
}

fn luminance(rgb24: u24) f32 {
    return 0.2126 * linear(@truncate(rgb24 >> 16)) +
        0.7152 * linear(@truncate(rgb24 >> 8)) +
        0.0722 * linear(@truncate(rgb24));
}

fn linear(channel: u8) f32 {
    const c = @as(f32, @floatFromInt(channel)) / 255.0;
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

fn encode(value: f32) u8 {
    const v = std.math.clamp(value, 0, 1);
    const c = if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(c * 255));
}

/// The opposite hue at the same perceived lightness, kept away from near-black
/// and near-white, where no hue shows. A gray has no hue, so it gets a gray of
/// another lightness.
pub fn complement(value: u24) u24 {
    const c: Lab = .fromHex(value);
    if (c.chroma() < gray_chroma) {
        return (Lab{ .l = if (c.l > 0.6) c.l - 0.25 else c.l + 0.25, .a = 0, .b = 0 }).toHex();
    }
    return (Lab{ .l = std.math.clamp(c.l, 0.45, 0.8), .a = -c.a, .b = -c.b }).toHex();
}

/// A very dark color of the same hue.
pub fn shade(value: u24) u24 {
    const c: Lab = .fromHex(value);
    return c.scaled(@min(1, 0.05 / @max(c.chroma(), 0.05)), 0.2).toHex();
}

const gray_chroma = 0.02;

/// OKLab: unlike in HSL, equal `l` looks equally light in every hue.
/// https://bottosson.github.io/posts/oklab/
const Lab = struct {
    l: f32,
    a: f32,
    b: f32,

    fn fromHex(value: u24) Lab {
        const r = linear(@truncate(value >> 16));
        const g = linear(@truncate(value >> 8));
        const b = linear(@truncate(value));

        const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
        const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
        const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);

        return .{
            .l = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            .a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            .b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
        };
    }

    /// Loses as much chroma as it takes to fit in sRGB.
    fn toHex(c: Lab) u24 {
        var fits: f32 = 0;
        var step: f32 = 1;
        for (0..12) |_| {
            if (fits + step <= 1 and inGamut(c.scaled(fits + step, c.l).toLinear())) fits += step;
            step /= 2;
        }

        const rgb_linear = c.scaled(fits, c.l).toLinear();
        return @as(u24, encode(rgb_linear[0])) << 16 |
            @as(u24, encode(rgb_linear[1])) << 8 |
            encode(rgb_linear[2]);
    }

    fn toLinear(c: Lab) [3]f32 {
        const l = cube(c.l + 0.3963377774 * c.a + 0.2158037573 * c.b);
        const m = cube(c.l - 0.1055613458 * c.a - 0.0638541728 * c.b);
        const s = cube(c.l - 0.0894841775 * c.a - 1.2914855480 * c.b);

        return .{
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        };
    }

    fn scaled(c: Lab, by: f32, l: f32) Lab {
        return .{ .l = l, .a = c.a * by, .b = c.b * by };
    }

    fn chroma(c: Lab) f32 {
        return std.math.hypot(c.a, c.b);
    }

    fn inGamut(channels: [3]f32) bool {
        for (channels) |v| {
            if (v < -0.001 or v > 1.001) return false;
        }
        return true;
    }

    fn cube(v: f32) f32 {
        return v * v * v;
    }
};

pub fn eql(a: Color, b: Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

/// f64 intermediates so t=0/t=1 round-trip to bit-exact endpoints.
fn mix(a: u32, b: u32, t: f32) u32 {
    if (t <= 0) return a;
    if (t >= 1) return b;

    const fa: f64 = @floatFromInt(a);
    const fb: f64 = @floatFromInt(b);
    const v = fa + (fb - fa) * @as(f64, t);
    return @intFromFloat(@round(v));
}

fn premultiply(v: u8, a: u8) u8 {
    return @intCast((@as(u16, v) * @as(u16, a) + 127) / 255);
}

test widen {
    try std.testing.expectEqual(@as(u32, 0), widen(0x00));
    try std.testing.expectEqual(@as(u32, 0xffffffff), widen(0xff));
    try std.testing.expectEqual(@as(u32, 0x80808080), widen(0x80));
}

test premultiply {
    // Opaque leaves the component alone, transparent zeroes it.
    try std.testing.expectEqual(@as(u8, 0x7a), premultiply(0x7a, 0xff));
    try std.testing.expectEqual(@as(u8, 0), premultiply(0x7a, 0x00));

    // Half alpha halves the component, rounding half up.
    try std.testing.expectEqual(@as(u8, 0x80), premultiply(0xff, 0x80));
}

test rgb {
    const c = rgb(0x7a, 0xa2, 0xf7);
    try std.testing.expectEqual(@as(u32, 0x7a7a7a7a), c.r);
    try std.testing.expectEqual(@as(u32, 0xa2a2a2a2), c.g);
    try std.testing.expectEqual(@as(u32, 0xf7f7f7f7), c.b);
    try std.testing.expectEqual(@as(u32, 0xffffffff), c.a);
}

test rgba {
    try std.testing.expectEqual(rgb(0x7a, 0xa2, 0xf7), rgba(0x7a, 0xa2, 0xf7, 0xff));

    const clear = rgba(0xff, 0xff, 0xff, 0x00);
    try std.testing.expectEqual(@as(u32, 0), clear.r);
    try std.testing.expectEqual(@as(u32, 0), clear.a);
}

test hex {
    try std.testing.expectEqual(rgb(0x7a, 0xa2, 0xf7), hex(0x7aa2f7));
    try std.testing.expectEqual(rgb(0, 0, 0), hex(0x000000));
    try std.testing.expectEqual(rgb(0xff, 0xff, 0xff), hex(0xffffff));
}

test lerp {
    const a = hex(0x504945);
    const b = hex(0x4c7a5d);

    // Endpoints are bit-exact, not just close.
    try std.testing.expectEqual(a, lerp(a, b, 0));
    try std.testing.expectEqual(b, lerp(a, b, 1));

    const mid = lerp(a, b, 0.5);
    try std.testing.expectApproxEqAbs(
        @as(f64, @floatFromInt(a.r)) / 2.0 + @as(f64, @floatFromInt(b.r)) / 2.0,
        @as(f64, @floatFromInt(mid.r)),
        1.0,
    );

    // Overshoot curves can push t outside [0, 1]. Must clamp, not overflow.
    try std.testing.expectEqual(a, lerp(a, b, -0.5));
    try std.testing.expectEqual(b, lerp(a, b, 1.5));
}

test eql {
    const a = hex(0x504945);
    const b = hex(0x504945);
    const c = hex(0x4c7a5d);

    try std.testing.expect(eql(a, b));
    try std.testing.expect(!eql(a, c));
}

test "text contrasts with its background" {
    try std.testing.expectEqual(@as(u24, 0xffffff), contrasting(0x000000));
    try std.testing.expectEqual(@as(u24, 0xffffff), contrasting(0x4c7a5d));
    try std.testing.expectEqual(@as(u24, 0x000000), contrasting(0x83a598));
    try std.testing.expectEqual(@as(u24, 0x000000), contrasting(0xffffff));
}

test "a flash lightens, darkens light colors, and ends on the exact color" {
    for ([_]u24{ 0x000000, 0x4c7a5d, 0x83a598, 0xf0f0f0, 0xffffff }) |value| {
        const base = hex(value);
        try std.testing.expectEqual(value, toHex(base));
        try std.testing.expect(eql(base, flash(base, 0)));
        try std.testing.expect(eql(base, flash(base, -0.2)));
        const lit = luminance(toHex(flash(base, 1)));
        if (value >= 0xf0f0f0) try std.testing.expect(lit < luminance(value)) else try std.testing.expect(lit > luminance(value));
    }
}

fn expectClose(expected: u24, actual: u24) !void {
    for ([_]u5{ 16, 8, 0 }) |shift| {
        const a: i32 = @as(u8, @truncate(expected >> shift));
        const b: i32 = @as(u8, @truncate(actual >> shift));
        if (@abs(a - b) > 1) {
            std.debug.print("expected 0x{x:0>6}, found 0x{x:0>6}\n", .{ expected, actual });
            return error.TestExpectedClose;
        }
    }
}

test "the complement has the opposite hue and the same lightness" {
    try expectClose(0x875f7d, complement(0x4c7a5d));
    try expectClose(0x9c6969, complement(0x458588));
    // Twice gives the first one back, unless it had to lose chroma.
    try expectClose(0x4c7a5d, complement(complement(0x4c7a5d)));
}

test "grays and extreme colors still get a different, visible complement" {
    for ([_]u24{ 0x000000, 0x504945, 0x808080, 0xffffff }) |gray| {
        const c: Lab = .fromHex(complement(gray));
        try std.testing.expect(c.chroma() < gray_chroma);
        try std.testing.expect(@abs(c.l - Lab.fromHex(gray).l) > 0.2);
    }
    for ([_]u24{ 0xffff00, 0x0000ff, 0x00ff00, 0x200000, 0xfff0f0 }) |value| {
        const c: Lab = .fromHex(complement(value));
        try std.testing.expect(c.l > 0.44 and c.l < 0.81);
    }
}

test "every color survives the round trip and has a dark shade" {
    var r: u32 = 0;
    while (r <= 0xff) : (r += 0x11) {
        var g: u32 = 0;
        while (g <= 0xff) : (g += 0x11) {
            var b: u32 = 0;
            while (b <= 0xff) : (b += 0x11) {
                const value: u24 = @intCast(r << 16 | g << 8 | b);
                try expectClose(value, Lab.fromHex(value).toHex());
                _ = complement(value);

                const dark: Lab = .fromHex(shade(value));
                try std.testing.expect(dark.l > 0.17 and dark.l < 0.23);
                try std.testing.expect(dark.chroma() < 0.06);
            }
        }
    }
    try expectClose(0x230c1f, shade(0x875f7d));
}

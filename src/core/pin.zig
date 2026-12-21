//
// pin.zig
//
// Pixel-exact image transforms and wheel zoom shared by floating pin windows.
//

const std = @import("std");

pub const Transform = enum(u32) {
    clockwise = 1,
    counterclockwise,
    horizontal,
    vertical,
};

const Row = @Vector(4, u32);
fn load(src: [*]const u32) Row {
    return src[0..4].*;
}
fn store(dst: [*]u32, row: Row) void {
    dst[0..4].* = row;
}
// Transpose 4x4 blocks in registers. Tile the larger surface to keep both
// read and write streams local, then handle any final rows and columns.
fn rotate(dst: [*]u32, src: [*]const u32, w: usize, h: usize, clockwise: bool) void {
    var top: usize = 0;
    while (top < h) : (top += 32) {
        var left: usize = 0;
        while (left < w) : (left += 32) {
            const bottom = @min(top + 32, h);
            const right = @min(left + 32, w);
            var y = top;
            while (y + 4 <= bottom) : (y += 4) {
                var x = left;
                while (x + 4 <= right) : (x += 4) {
                    const a = load(src + y * w + x);
                    const b = load(src + (y + 1) * w + x);
                    const c = load(src + (y + 2) * w + x);
                    const d = load(src + (y + 3) * w + x);
                    const ab = @shuffle(u32, a, b, [4]i32{ 0, -1, 1, -2 });
                    const cd = @shuffle(u32, c, d, [4]i32{ 0, -1, 1, -2 });
                    const ef = @shuffle(u32, a, b, [4]i32{ 2, -3, 3, -4 });
                    const gh = @shuffle(u32, c, d, [4]i32{ 2, -3, 3, -4 });
                    if (clockwise) {
                        const out = dst + x * h + (h - 4 - y);
                        store(out, @shuffle(u32, ab, cd, [4]i32{ -2, -1, 1, 0 }));
                        store(out + h, @shuffle(u32, ab, cd, [4]i32{ -4, -3, 3, 2 }));
                        store(out + h * 2, @shuffle(u32, ef, gh, [4]i32{ -2, -1, 1, 0 }));
                        store(out + h * 3, @shuffle(u32, ef, gh, [4]i32{ -4, -3, 3, 2 }));
                    } else {
                        const out = dst + (w - 4 - x) * h + y;
                        store(out + h * 3, @shuffle(u32, ab, cd, [4]i32{ 0, 1, -1, -2 }));
                        store(out + h * 2, @shuffle(u32, ab, cd, [4]i32{ 2, 3, -3, -4 }));
                        store(out + h, @shuffle(u32, ef, gh, [4]i32{ 0, 1, -1, -2 }));
                        store(out, @shuffle(u32, ef, gh, [4]i32{ 2, 3, -3, -4 }));
                    }
                }
                for (x..right) |xx| {
                    for (y..y + 4) |yy| {
                        const i = if (clockwise) xx * h + (h - 1 - yy) else (w - 1 - xx) * h + yy;
                        dst[i] = src[yy * w + xx];
                    }
                }
            }
            for (y..bottom) |yy| {
                for (left..right) |xx| {
                    const i = if (clockwise) xx * h + (h - 1 - yy) else (w - 1 - xx) * h + yy;
                    dst[i] = src[yy * w + xx];
                }
            }
        }
    }
}
// Turns swap dimensions without resampling the image.
pub fn transform(dst: [*]u32, src: [*]const u32, width: usize, height: usize, op: Transform) void {
    switch (op) {
        .vertical => {
            for (0..height) |y| {
                const from = src + (height - 1 - y) * width;
                @memcpy(dst[y * width ..][0..width], from[0..width]);
            }
        },
        .horizontal => {
            for (0..height) |y| {
                const row = src + y * width;
                const output = dst + y * width;
                var x: usize = 0;
                while (x + 4 <= width) : (x += 4) {
                    const key = load(row + (width - 4 - x));
                    store(output + x, @shuffle(u32, key, key, [4]i32{ 3, 2, 1, 0 }));
                }
                for (x..width) |i| output[i] = row[width - 1 - i];
            }
        },
        .clockwise, .counterclockwise => rotate(dst, src, width, height, op == .clockwise),
    }
}

// With zero steps, clamp a drag or pinch without snapping it to 1:1.
pub fn zoom(current: f32, steps: i32, longest: i32, initial_fit: f32) f32 {
    var z = current;
    if (steps != 0) {
        const factor: f32 = if (steps > 0) 1.1 else 1.0 / 1.1;
        for (0..@abs(std.math.clamp(steps, -40, 40))) |_| z *= factor;
        if ((current < 1 and z > 1) or (current > 1 and z < 1) or @abs(z - 1) < 0.02) z = 1;
    }
    const minimum = @min(0.05, initial_fit);
    const limit = @min(16.0, 16000.0 / @as(f32, @floatFromInt(@max(1, longest))));
    return @min(limit, @max(minimum, z));
}

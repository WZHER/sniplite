//
// draw.zig
//
// Anti-aliased 32bpp BGRA software rasterizer backed by SIMD span kernels.
//

const std = @import("std");
const types = @import("types.zig");
const pixel = @import("pixel.zig");

const Rect = types.Rect;

// Clip-bounded BGRA pixel drawing target.
pub const Surface = struct {
    pixels: [*]u32,
    background: ?*const Surface = null,
    stride: i32,
    origin_x: i32 = 0,
    origin_y: i32 = 0,
    clip: Rect,
    // A partial repaint still measures text, lenses and mosaic cells on
    // the original canvas. Only writes are restricted to the damaged area.
    viewport: ?Rect = null,

    pub fn extent(self: *const Surface) Rect {
        return self.viewport orelse self.clip;
    }

    pub fn clear(self: *const Surface, rect: Rect, bgra: u32) void {
        const r = rect.intersect(self.clip);
        if (r.is_empty()) return;
        const width: usize = @intCast(r.width());
        if (r.width() == self.stride) {
            @memset(self.pixel_ptr(r.left, r.top)[0 .. width * @as(usize, @intCast(r.height()))], bgra);
            return;
        }
        var y = r.top;
        while (y < r.bottom) : (y += 1) @memset(self.pixel_ptr(r.left, y)[0..width], bgra);
    }

    // Return a pointer to pixel (x, y) in surface world coordinates.
    pub inline fn pixel_ptr(self: *const Surface, x: i32, y: i32) [*]u32 {
        const row_offset: usize = @intCast(y - self.origin_y);
        const col_offset: usize = @intCast(x - self.origin_x);
        const stride_u: usize = @intCast(self.stride);
        return self.pixels + row_offset * stride_u + col_offset;
    }
};

// Reusable coverage row buffer for scanline rasterization without heap churn.
pub const MAX_SCAN_WIDTH = 8192;
const Vec4 = @Vector(4, f32);

// Convert to the integer scanline boundary directly on baseline x86,
// which would otherwise call floorf and ceilf in each span.
inline fn floor_i32(value: f32) i32 {
    const i: i32 = @intFromFloat(value);
    return i - @as(i32, @intFromBool(@as(f32, @floatFromInt(i)) > value));
}

inline fn ceil_i32(value: f32) i32 {
    return -floor_i32(-value);
}

inline fn splat(value: f32) Vec4 {
    return @splat(value);
}

inline fn centers(x: i32) Vec4 {
    return splat(@floatFromInt(x)) + Vec4{ 0.5, 1.5, 2.5, 3.5 };
}

inline fn unit(v: Vec4) Vec4 {
    const positive = @select(f32, v > splat(0), v, splat(0));
    return @select(f32, positive < splat(1), positive, splat(1));
}

inline fn coverage(v: Vec4) @Vector(4, u8) {
    return @intFromFloat(unit(v) * splat(255) + splat(0.5));
}

// Fill an opaque rectangle inside the surface clip.
pub fn fill_rect(surf: *const Surface, rect: Rect, color_rgb: u32) void {
    const r = rect.intersect(surf.clip);
    if (r.is_empty()) return;

    const bgra = pixel.color_to_bgra(color_rgb, 255);
    const width_u: usize = @intCast(r.right - r.left);
    var y: i32 = r.top;
    while (y < r.bottom) : (y += 1) {
        pixel.fill_solid_span(surf.pixel_ptr(r.left, y), width_u, bgra);
    }
}

// Fill a translucent rectangle with uniform alpha (0..255).
pub fn fill_rect_alpha(surf: *const Surface, rect: Rect, color_rgb: u32, alpha: u8) void {
    const r = rect.intersect(surf.clip);
    if (r.is_empty() or alpha == 0) return;

    const width_u: usize = @intCast(r.right - r.left);
    var y: i32 = r.top;
    while (y < r.bottom) : (y += 1) {
        pixel.blend_solid_span(surf.pixel_ptr(r.left, y), width_u, color_rgb, alpha);
    }
}

// Fill a rounded rectangle with anti-aliased corner coverage.
pub fn fill_rounded_rect(
    surf: *const Surface,
    rect: Rect,
    radius: f32,
    color_rgb: u32,
    alpha: u8,
) void {
    const r = rect.intersect(surf.clip);
    if (r.is_empty() or alpha == 0) return;

    const w: usize = @intCast(r.right - r.left);
    if (w > MAX_SCAN_WIDTH) return;

    const rad = @min(radius, @min(@as(f32, @floatFromInt(rect.width())) * 0.5, @as(f32, @floatFromInt(rect.height())) * 0.5));
    const left_f: f32 = @floatFromInt(rect.left);
    const top_f: f32 = @floatFromInt(rect.top);
    const right_f: f32 = @floatFromInt(rect.right);
    const bottom_f: f32 = @floatFromInt(rect.bottom);

    var mask_row: [MAX_SCAN_WIDTH]u8 = undefined;
    var y: i32 = r.top;
    while (y < r.bottom) : (y += 1) {
        const py: f32 = @as(f32, @floatFromInt(y)) + 0.5;
        const dy_top = top_f + rad - py;
        const dy_bot = py - (bottom_f - rad);
        const dy = @max(dy_top, @max(dy_bot, 0.0));

        if (dy == 0.0) {
            pixel.blend_solid_span(surf.pixel_ptr(r.left, y), w, color_rgb, alpha);
            continue;
        }

        var x: i32 = r.left;
        while (x < r.right) : (x += 1) {
            const px: f32 = @as(f32, @floatFromInt(x)) + 0.5;
            const dx_left = left_f + rad - px;
            const dx_right = px - (right_f - rad);
            const dx = @max(dx_left, @max(dx_right, 0.0));
            const dist = @sqrt(dx * dx + dy * dy) - rad;
            const cov = @min(@max(0.5 - dist, 0.0), 1.0);
            mask_row[@intCast(x - r.left)] = @intFromFloat(cov * 255.0 + 0.5);
        }
        pixel.blend_mask_span(surf.pixel_ptr(r.left, y), &mask_row, w, color_rgb, alpha);
    }
}

// Draw an inward rectangular border of thickness pixels.
pub fn draw_frame(surf: *const Surface, rect: Rect, thickness: i32, color_rgb: u32, alpha: u8) void {
    if (rect.is_empty() or thickness <= 0) return;
    const t = @min(thickness, @min(rect.width(), rect.height()));
    fill_rect_alpha(surf, .{ .left = rect.left, .top = rect.top, .right = rect.right, .bottom = rect.top + t }, color_rgb, alpha);
    fill_rect_alpha(surf, .{ .left = rect.left, .top = rect.bottom - t, .right = rect.right, .bottom = rect.bottom }, color_rgb, alpha);
    fill_rect_alpha(surf, .{ .left = rect.left, .top = rect.top + t, .right = rect.left + t, .bottom = rect.bottom - t }, color_rgb, alpha);
    fill_rect_alpha(surf, .{ .left = rect.right - t, .top = rect.top + t, .right = rect.right, .bottom = rect.bottom - t }, color_rgb, alpha);
}

// Compute shortest squared distance from point (px, py) to segment (x0, y0)-(x1, y1).
pub inline fn point_to_segment_dist_sq(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32) f32 {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const len_sq = dx * dx + dy * dy;
    if (len_sq <= 1e-6) {
        const vx = px - x0;
        const vy = py - y0;
        return vx * vx + vy * vy;
    }
    const t = @min(@max(((px - x0) * dx + (py - y0) * dy) / len_sq, 0.0), 1.0);
    const cx = x0 + t * dx - px;
    const cy = y0 + t * dy - py;
    return cx * cx + cy * cy;
}

// Draw an anti-aliased line segment with round caps.
pub fn draw_line(
    surf: *const Surface,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    stroke_width: f32,
    color_rgb: u32,
    alpha: u8,
) void {
    const pts = [_]f32{ x0, y0, x1, y1 };
    draw_polyline(surf, &pts, stroke_width, color_rgb, alpha, false);
}

// Draw an anti-aliased polyline with optional multiply blend (for highlighters).
pub fn draw_polyline(
    surf: *const Surface,
    xy: []const f32,
    stroke_width: f32,
    color_rgb: u32,
    alpha: u8,
    multiply: bool,
) void {
    const point_count = xy.len / 2;
    if (point_count == 0 or alpha == 0) return;

    const half_w = @max(stroke_width * 0.5, 0.5);
    const pad = half_w + 1.5;

    var min_x: f32 = xy[0];
    var max_x: f32 = xy[0];
    var min_y: f32 = xy[1];
    var max_y: f32 = xy[1];
    var idx: usize = 1;
    while (idx < point_count) : (idx += 1) {
        const px = xy[idx * 2];
        const py = xy[idx * 2 + 1];
        min_x = @min(min_x, px);
        max_x = @max(max_x, px);
        min_y = @min(min_y, py);
        max_y = @max(max_y, py);
    }

    const bounds = (Rect{
        .left = @intFromFloat(@floor(min_x - pad)),
        .top = @intFromFloat(@floor(min_y - pad)),
        .right = @intFromFloat(@ceil(max_x + pad)),
        .bottom = @intFromFloat(@ceil(max_y + pad)),
    }).intersect(surf.clip);
    if (bounds.is_empty()) return;

    const span_w: usize = @intCast(bounds.right - bounds.left);
    if (span_w > MAX_SCAN_WIDTH) return;

    // A final vector may straddle the segment by three bytes. Outside
    // the padded stroke coverage is zero, and clipping applies at blend.
    var mask_row: [MAX_SCAN_WIDTH + 3]u8 = undefined;
    const segment_count = @max(1, point_count - 1);
    const delta: usize = if (point_count == 1) 0 else 2;
    // Bin contiguous segments into 64 vertical bands. One bit refers to a
    // group of adjacent segments, so scratch space is independent of path length.
    const rows = @divTrunc(bounds.height() + 63, 64);
    const group = (segment_count + 63) / 64;
    // One or two segments need only the existing per-row bounds checks.
    var bands: [64]u64 = undefined;
    if (segment_count > 2) {
        bands = @splat(0);
        for (0..segment_count) |i| {
            const ay = xy[i * 2 + 1];
            const by = xy[i * 2 + delta + 1];
            const top = @max(bounds.top, floor_i32((if (ay < by) ay else by) - pad));
            const bottom = @min(bounds.bottom, ceil_i32((if (ay > by) ay else by) + pad));
            if (bottom <= top) continue;
            const from: usize = @intCast(@divTrunc(top - bounds.top, rows));
            const to: usize = @intCast(@divTrunc(bottom - bounds.top - 1, rows) + 1);
            for (bands[from..to]) |*band| band.* |= @as(u64, 1) << @intCast(i / group);
        }
    }
    @memset(mask_row[0 .. span_w + 3], 0);

    var y: i32 = bounds.top;
    while (y < bounds.bottom) : (y += 1) {
        const py: f32 = @as(f32, @floatFromInt(y)) + 0.5;
        var first = bounds.right;
        var end = bounds.left;

        var touched: u64 = 0;
        var groups = if (segment_count <= 2) (@as(u64, 1) << @intCast(segment_count)) - 1 else bands[@intCast(@divTrunc(y - bounds.top, rows))];
        while (groups != 0) : (groups &= groups - 1) {
            const start = @ctz(groups) * group;
            for (start..@min(start + group, segment_count)) |seg| {
                const ay = xy[seg * 2 + 1];
                const by = xy[seg * 2 + delta + 1];
                if ((py < ay - pad and py < by - pad) or (py > ay + pad and py > by + pad)) continue;
                const ax = xy[seg * 2];
                const bx = xy[seg * 2 + delta];

                // Restrict a diagonal to its intersection with this scanline's
                // coverage band. Long strokes no longer visit their entire box.
                var left = if (ax < bx) ax else bx;
                var right = if (ax > bx) ax else bx;
                if (@abs(by - ay) > 2 * pad) {
                    const slope = (bx - ax) / (by - ay);
                    const center = ax + (py - ay) * slope;
                    const extent = @abs(slope) * pad;
                    if (center - extent > left) left = center - extent;
                    if (center + extent < right) right = center + extent;
                }
                // The extra pixel in pad covers truncation on either side of zero.
                const seg_left = @max(bounds.left, @as(i32, @intFromFloat(left - pad)));
                const seg_right = @min(bounds.right, @as(i32, @intFromFloat(right + pad)));
                if (seg_left >= seg_right) continue;
                first = @min(first, seg_left);
                end = @max(end, seg_right);
                const lo: u6 = @intCast(@as(usize, @intCast(seg_left - bounds.left)) / 128);
                const hi: u6 = @intCast(@as(usize, @intCast(seg_right - 1 - bounds.left)) / 128);
                touched |= (~@as(u64, 0) << lo) & (~@as(u64, 0) >> (63 - hi));

                const dx = bx - ax;
                const dy = by - ay;
                const len_sq = dx * dx + dy * dy;
                var px = centers(seg_left);
                var x = seg_left;
                while (x < seg_right) : (x += 4) {
                    const dot = (px - splat(ax)) * splat(dx) + splat((py - ay) * dy);
                    const t = if (len_sq <= 1e-6) splat(0) else unit(dot / splat(len_sq));
                    const vx = splat(ax) + t * splat(dx) - px;
                    const vy = splat(ay) + t * splat(dy) - splat(py);
                    const cov = coverage(splat(half_w + 0.5) - @sqrt(vx * vx + vy * vy));
                    const col: usize = @intCast(x - bounds.left);
                    const prev: @Vector(4, u8) = mask_row[col..][0..4].*;
                    px += splat(4);
                    mask_row[col..][0..4].* = @max(prev, cov);
                }
            }
        }

        // Blend overlap once. Skip empty 128-pixel tiles between disjoint
        // sections of a path, and clear only the coverage bytes we touched.
        while (touched != 0) : (touched &= touched - 1) {
            const tile = bounds.left + @as(i32, @ctz(touched)) * 128;
            // Padding is already clear. Let the span kernels handle full
            // vectors, but never touch the destination beyond its clip.
            const l = @max(tile, bounds.left + ((first - bounds.left) & ~@as(i32, 7)));
            const r = @min(tile + 128, bounds.right, bounds.left + ((end - bounds.left + 7) & ~@as(i32, 7)));
            const mask = mask_row[@intCast(l - bounds.left)..@intCast(r - bounds.left)];
            const dst = surf.pixel_ptr(l, y);
            if (multiply) {
                const bg = if (surf.background) |image| image.pixel_ptr(l, y) else null;
                pixel.blend_multiply_mask_span(dst, mask.ptr, mask.len, color_rgb, alpha, bg);
            } else {
                pixel.blend_mask_span(dst, mask.ptr, mask.len, color_rgb, alpha);
            }
            @memset(mask, 0);
        }
    }
}

// Draw an anti-aliased ellipse outline.
pub fn draw_ellipse(
    surf: *const Surface,
    cx: f32,
    cy: f32,
    rx: f32,
    ry: f32,
    stroke_width: f32,
    color_rgb: u32,
    alpha: u8,
) void {
    if (rx <= 0.5 or ry <= 0.5 or alpha == 0) return;

    const half_w = @max(stroke_width * 0.5, 0.5);
    const pad = half_w + 1.5;
    const bounds = (Rect{
        .left = @intFromFloat(@floor(cx - rx - pad)),
        .top = @intFromFloat(@floor(cy - ry - pad)),
        .right = @intFromFloat(@ceil(cx + rx + pad)),
        .bottom = @intFromFloat(@ceil(cy + ry + pad)),
    }).intersect(surf.clip);
    if (bounds.is_empty()) return;

    const inv_rx2 = 1.0 / (rx * rx);
    const inv_ry2 = 1.0 / (ry * ry);
    // Solve (t - m)^2 <= pad^2 * (4*t/rx^2 + gy^2), t = dx^2/rx^2.
    // The two roots bound the visible ring. Keep the wider pad for rounding
    // and evaluate the original coverage only inside those spans.
    const q = 2 * pad * pad * inv_rx2;
    var mask_row: [256]u8 = undefined;

    var y: i32 = bounds.top;
    while (y < bounds.bottom) : (y += 1) {
        const dy = (@as(f32, @floatFromInt(y)) + 0.5) - cy;
        const dy2_term = dy * dy * inv_ry2;
        const gy = 2.0 * dy * inv_ry2;
        const m = 1.0 - dy2_term;
        const delta = @sqrt(@max(0, q * (q + 2 * m) + pad * pad * gy * gy));
        const extent = rx * @sqrt(@max(0, m + q + delta)) + 1;
        const outer = if (extent < rx + pad) extent else rx + pad;
        const inner = @max(0, rx * @sqrt(@max(0, m + q - delta)) - 1);
        const left = @max(bounds.left, floor_i32(cx - outer));
        const right = @min(bounds.right, ceil_i32(cx + outer));
        const gap_left: i32 = ceil_i32(cx - inner);
        const gap_right: i32 = floor_i32(cx + inner);
        var begin = left;
        while (begin < right) {
            if (begin >= gap_left and begin < gap_right) {
                begin = gap_right;
                continue;
            }
            const edge = if (begin < gap_left and gap_left < gap_right) @min(gap_left, right) else right;
            const end = @min(edge, begin + @as(i32, mask_row.len));
            var px = centers(begin);
            var x = begin;
            while (x < end) : (x += 4) {
                const dx = px - splat(cx);
                px += splat(4);
                const f = dx * dx * splat(inv_rx2) + splat(dy2_term) - splat(1);
                const gx = splat(2) * dx * splat(inv_rx2);
                const grad = @sqrt(gx * gx + splat(gy * gy));
                const dist = @select(f32, grad > splat(1e-6), @abs(f) / grad, splat(half_w + 2));
                const col: usize = @intCast(x - begin);
                mask_row[col..][0..4].* = coverage(splat(half_w + 0.5) - dist);
            }
            pixel.blend_mask_span(surf.pixel_ptr(begin, y), &mask_row, @intCast(end - begin), color_rgb, alpha);
            begin = end;
        }
    }
}

// Draw a filled anti-aliased circle (disc).
pub fn draw_disc(
    surf: *const Surface,
    cx: f32,
    cy: f32,
    radius: f32,
    color_rgb: u32,
    alpha: u8,
) void {
    if (radius <= 0.0 or alpha == 0) return;

    const pad = radius + 1.5;
    const bounds = (Rect{
        .left = @intFromFloat(@floor(cx - pad)),
        .top = @intFromFloat(@floor(cy - pad)),
        .right = @intFromFloat(@ceil(cx + pad)),
        .bottom = @intFromFloat(@ceil(cy + pad)),
    }).intersect(surf.clip);
    if (bounds.is_empty()) return;

    const span_w: usize = @intCast(bounds.right - bounds.left);
    if (span_w > MAX_SCAN_WIDTH) return;

    var mask_row: [MAX_SCAN_WIDTH]u8 = undefined;
    var y: i32 = bounds.top;
    while (y < bounds.bottom) : (y += 1) {
        const dy = (@as(f32, @floatFromInt(y)) + 0.5) - cy;
        const dy2 = dy * dy;
        var x: i32 = bounds.left;
        while (x < bounds.right) : (x += 1) {
            const dx = (@as(f32, @floatFromInt(x)) + 0.5) - cx;
            const dist = @sqrt(dx * dx + dy2) - radius;
            const cov = @min(@max(0.5 - dist, 0.0), 1.0);
            mask_row[@intCast(x - bounds.left)] = @intFromFloat(cov * 255.0 + 0.5);
        }
        pixel.blend_mask_span(surf.pixel_ptr(bounds.left, y), &mask_row, span_w, color_rgb, alpha);
    }
}

// Draw a filled anti-aliased convex polygon using signed edge half-planes.
pub fn draw_convex_polygon(
    surf: *const Surface,
    xy: []const f32,
    color_rgb: u32,
    alpha: u8,
) void {
    const n = xy.len / 2;
    if (n < 3 or alpha == 0) return;

    var min_x: f32 = xy[0];
    var max_x: f32 = xy[0];
    var min_y: f32 = xy[1];
    var max_y: f32 = xy[1];
    var area2: f32 = 0.0;

    for (0..n) |i| {
        const j = (i + 1) % n;
        const ax = xy[i * 2];
        const ay = xy[i * 2 + 1];
        const bx = xy[j * 2];
        const by = xy[j * 2 + 1];
        min_x = @min(min_x, ax);
        max_x = @max(max_x, ax);
        min_y = @min(min_y, ay);
        max_y = @max(max_y, ay);
        area2 += ax * by - bx * ay;
    }
    if (@abs(area2) < 1e-4) return;
    const winding: f32 = if (area2 > 0.0) 1.0 else -1.0;

    const bounds = (Rect{
        .left = @intFromFloat(@floor(min_x - 1.0)),
        .top = @intFromFloat(@floor(min_y - 1.0)),
        .right = @intFromFloat(@ceil(max_x + 1.0)),
        .bottom = @intFromFloat(@ceil(max_y + 1.0)),
    }).intersect(surf.clip);
    if (bounds.is_empty()) return;

    const span_w: usize = @intCast(bounds.right - bounds.left);
    if (span_w > MAX_SCAN_WIDTH) return;

    // Precompute normalized inward edge normals (up to 16 vertices).
    if (n > 16) return;
    var nx: [16]f32 = undefined;
    var ny: [16]f32 = undefined;
    var nd: [16]f32 = undefined;
    for (0..n) |i| {
        const j = (i + 1) % n;
        const ex = xy[j * 2] - xy[i * 2];
        const ey = xy[j * 2 + 1] - xy[i * 2 + 1];
        const len = @sqrt(ex * ex + ey * ey);
        const inv = if (len > 1e-6) winding / len else 0.0;
        nx[i] = -ey * inv;
        ny[i] = ex * inv;
        nd[i] = if (inv == 0) std.math.inf(f32) else -(nx[i] * xy[i * 2] + ny[i] * xy[i * 2 + 1]);
    }

    var mask_row: [MAX_SCAN_WIDTH]u8 = undefined;
    var y: i32 = bounds.top;
    while (y < bounds.bottom) : (y += 1) {
        const py: f32 = @as(f32, @floatFromInt(y)) + 0.5;
        var x: i32 = bounds.left;
        while (x < bounds.right) : (x += 1) {
            const px: f32 = @as(f32, @floatFromInt(x)) + 0.5;
            var min_dist: f32 = 1e9;
            for (0..n) |i| {
                const dist = nx[i] * px + ny[i] * py + nd[i];
                min_dist = @min(min_dist, dist);
            }
            const cov = @min(@max(min_dist + 0.5, 0.0), 1.0);
            mask_row[@intCast(x - bounds.left)] = @intFromFloat(cov * 255.0 + 0.5);
        }
        pixel.blend_mask_span(surf.pixel_ptr(bounds.left, y), &mask_row, span_w, color_rgb, alpha);
    }
}

pub fn arrow_head_length(len: f32, width: f32) f32 {
    return @min(len * 0.45, @max(width * 4.5, 16.0));
}

// Use the same wings, notch and shaft profile for rendering and picking.
pub const ArrowShape = struct {
    const slope = 0.46;
    const back = 0.24 / slope;

    len: f32,
    notch: f32,
    shaft: f32,
    half: f32,
    tail: f32,
    taper: f32,
    uniform: bool,
    pattern: u8,
    count: f32,
    step: f32,
    dash: f32,
    pad: f32,

    pub fn init(len: f32, width: f32, uniform: bool, pattern: u8) ArrowShape {
        const head = arrow_head_length(len, width);
        const notch = head * 0.76;
        const shaft = len - notch;
        const half = @max(width * 0.5, 0.5);
        const tail = if (uniform) half else @max(width * 0.28, 0.9);
        const neck = if (uniform or pattern != 0) half else @max(width * 0.78, 2.4);
        const count = pattern_count(shaft, width, pattern);
        const step = shaft / @max(1, count);
        return .{
            .len = len,
            .notch = notch,
            .shaft = shaft,
            .half = half,
            .tail = tail,
            .taper = (neck - tail) / shaft,
            .uniform = uniform,
            .pattern = pattern,
            .count = count,
            .step = step,
            .dash = if (pattern == 2) 0 else step * 0.25,
            .pad = @max(head * slope, neck) + 1,
        };
    }

    // Positive inside the painted area, negative outside.
    pub fn coverage_px(self: *const ArrowShape, along: f32, side: f32) f32 {
        const tip = self.len - along;
        const outer = (tip * slope - side) / @sqrt(1 + slope * slope);
        const inner = (self.notch - tip + side * back) / @sqrt(1 + back * back);
        var body: f32 = undefined;
        if (self.pattern != 0 and self.count > 0) {
            const center = @max(0, @min(self.count, @round(along / self.step))) * self.step;
            const edge = @max(0, center - self.dash - along, along - @min(self.shaft, center + self.dash), -along);
            const r = if (self.uniform) self.half else @max(0.5, self.half * (0.55 + 0.45 * center / self.shaft));
            body = r - @sqrt(edge * edge + side * side);
        } else if (self.uniform or self.pattern != 0) {
            const edge = @max(0, -along, along - self.shaft);
            body = self.half - @sqrt(edge * edge + side * side);
        } else {
            body = @min(along, self.shaft + 1.5 - along, self.tail + self.taper * @min(self.shaft, along) - side);
        }
        return @max(body, @min(outer, inner));
    }
};

// Draw an arrow in either tapered (style 0) or uniform-shaft (style 1) form.
pub fn draw_arrow(
    surf: *const Surface,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    stroke_width: f32,
    color_rgb: u32,
    alpha: u8,
    uniform_shaft: bool,
    pattern: u8,
) void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1.0) return;

    const ux = dx / len;
    const uy = dy / len;
    const shape = ArrowShape.init(len, stroke_width, uniform_shaft, pattern);

    // Both sides of the notch share one coverage mask with the shaft. Blending
    // adjacent triangles separately leaves a translucent line through the tip.
    const pad = shape.pad;
    const bounds = (Rect{
        .left = floor_i32(@min(x0, x1) - pad),
        .right = ceil_i32(@max(x0, x1) + pad),
        .top = floor_i32(@min(y0, y1) - pad),
        .bottom = ceil_i32(@max(y0, y1) + pad),
    }).intersect(surf.clip);
    if (bounds.is_empty()) return;

    // Bound diagonal strokes to the band around the axis, even on wide desktops.
    var mask: [512]u8 = undefined;
    var y = bounds.top;
    while (y < bounds.bottom) : (y += 1) {
        const ry = @as(f32, @floatFromInt(y)) + 0.5 - y0;
        var x = bounds.left;
        var end = bounds.right;
        if (@abs(uy) > 0.01) {
            const mid = x0 + ry * ux / uy;
            const radius = pad / @abs(uy);
            x = @max(x, floor_i32(mid - radius));
            end = @min(end, ceil_i32(mid + radius));
        }
        while (x < end) {
            const n: usize = @intCast(@min(end - x, mask.len));
            for (mask[0..n], 0..) |*out, i| {
                const rx = @as(f32, @floatFromInt(x + @as(i32, @intCast(i)))) + 0.5 - x0;
                const along = rx * ux + ry * uy;
                const side = @abs(rx * uy - ry * ux);
                const coverage_px = shape.coverage_px(along, side);
                out.* = @intFromFloat(@min(1, @max(0, coverage_px + 0.5)) * 255 + 0.5);
            }
            pixel.blend_mask_span(surf.pixel_ptr(x, y), &mask, n, color_rgb, alpha);
            x += @intCast(n);
        }
    }
}

const MosaicPair = @Vector(8, u16);

inline fn mosaic_pair(p: [*]const u32) MosaicPair {
    const bytes: @Vector(8, u8) = @bitCast(p[0..2].*);
    return bytes;
}

// Sum at most 256 pixels before combining the two BGRA groups.
inline fn mosaic_sum(pair: MosaicPair) @Vector(4, u16) {
    const lo = @shuffle(u16, pair, undefined, [4]i32{ 0, 1, 2, 3 });
    const hi = @shuffle(u16, pair, undefined, [4]i32{ 4, 5, 6, 7 });
    return lo + hi;
}

// Whole preset cells share a constant width, divisor and vector store.
fn mosaic_row(comptime side: usize, dst: [*]u32, src: [*]const u32, dst_stride: usize, src_stride: usize, width: usize) void {
    comptime std.debug.assert(side <= 16 and side % 2 == 0);
    const n = side * side;
    // For sum <= 255*n the reciprocal error stays below 1/n. This
    // preserves floor division without scalar divides on small builds.
    const shift = 8 + @as(comptime_int, comptime std.math.log2_int_ceil(usize, n * n));
    const inv = ((1 << shift) + n - 1) / n;
    const Wide = @Vector(4, u32);
    var x: usize = 0;
    while (x < width) : (x += side) {
        var pair: MosaicPair = @splat(0);
        for (0..side) |y| {
            const p = src + y * src_stride + x;
            inline for (0..side / 2) |i| pair += mosaic_pair(p + 2 * i);
        }
        const sum: Wide = mosaic_sum(pair);
        const avg: @Vector(4, u8) = @intCast((sum * @as(Wide, @splat(inv))) >> @splat(shift));
        const color = @as(u32, @bitCast(avg)) | 0xff000000;
        for (0..side) |y| (dst + y * dst_stride + x)[0..side].* = @as(@Vector(side, u32), @splat(color));
    }
}

const MosaicQuad = @Vector(16, u16);

inline fn mosaic_quad(p: [*]const u32) MosaicQuad {
    const bytes: *align(4) const @Vector(16, u8) = @ptrCast(p);
    return bytes.*;
}

inline fn mosaic_color(sum: @Vector(4, u64), inv: u64) u32 {
    return pixel.pack_bgra(
        @intCast((sum[2] * inv) >> 32),
        @intCast((sum[1] * inv) >> 32),
        @intCast((sum[0] * inv) >> 32),
        255,
    );
}

// Process scaled cells of 8 to 32 pixels. The last eight
// columns may overlap earlier ones. Mask double-counted lanes only once
// per cell, then reuse the same in-bounds overlap when filling it.
fn mosaic_scaled(dst: [*]u32, src: [*]const u32, dst_stride: usize, src_stride: usize, width: usize, side: usize, inv: u64) void {
    const last = side - 8;
    const tail: @Vector(4, usize) = @splat((side - 1) % 8 + 1);
    const all: @Vector(4, u64) = @splat(~@as(u64, 0));
    const a: MosaicQuad = @bitCast(@select(u64, @as(@Vector(4, usize), .{ 7, 6, 5, 4 }) < tail, all, ~all));
    const b: MosaicQuad = @bitCast(@select(u64, @as(@Vector(4, usize), .{ 3, 2, 1, 0 }) < tail, all, ~all));
    var x: usize = 0;
    while (x < width) : (x += side) {
        var body: MosaicQuad = @splat(0);
        var lo: MosaicQuad = @splat(0);
        var hi: MosaicQuad = @splat(0);
        for (0..side) |y| {
            const p = src + x + y * src_stride;
            var i: usize = 0;
            while (i < last) : (i += 8) body += mosaic_quad(p + i) + mosaic_quad(p + i + 4);
            lo += mosaic_quad(p + last);
            hi += mosaic_quad(p + last + 4);
        }
        // At side 32 each lane holds at most 8 * 32 * 255 = 65280.
        const channels = body + (lo & a) + (hi & b);
        var sum: @Vector(4, u32) = @splat(0);
        inline for (0..4) |k| {
            const n = 4 * k;
            sum += @as(@Vector(4, u32), @shuffle(u16, channels, undefined, [4]i32{ n, n + 1, n + 2, n + 3 }));
        }
        const fill: @Vector(8, u32) = @splat(mosaic_color(sum, inv));
        for (0..side) |y| {
            const p = dst + x + y * dst_stride;
            var i: usize = 0;
            while (i < last) : (i += 8) p[i..][0..8].* = fill;
            p[last..][0..8].* = fill;
        }
    }
}

// Pixelate rect on dst using average block colors sampled from src.
pub fn draw_mosaic(dst: *const Surface, src: *const Surface, area: Rect, block_size: i32) void {
    const cells = area.intersect(dst.extent()).intersect(src.clip);
    const r = cells.intersect(dst.clip);
    if (r.is_empty()) return;

    const block = @max(block_size, 2);
    // The same exact reciprocal bound covers n <= 4096 pixels at 32 bits.
    const square = @as(usize, @intCast(block)) * @as(usize, @intCast(block));
    const inv = if (square <= 4096) 0xffffffff / square + 1 else 0;
    const start = @divFloor(r.left, block) * block;
    const end = @divFloor(r.right, block) * block;
    var by: i32 = @divFloor(r.top, block) * block;
    while (by < r.bottom) : (by += block) {
        const y0 = @max(by, cells.top);
        const y1 = @min(by + block, cells.bottom);
        var bx = start;
        while (bx < r.right) : (bx += block) {
            if ((block == 2 or block == 6 or (block >= 8 and block <= 32)) and bx >= r.left and bx < end and by >= r.top and by + block <= r.bottom) {
                const out = dst.pixel_ptr(bx, by);
                const input = src.pixel_ptr(bx, by);
                const pitch: usize = @intCast(dst.stride);
                const stride: usize = @intCast(src.stride);
                const run: usize = @intCast(end - bx);
                switch (block) {
                    inline 2, 6, 10, 16 => |side| mosaic_row(side, out, input, pitch, stride, run),
                    else => mosaic_scaled(out, input, pitch, stride, run, @intCast(block), inv),
                }
                bx = end - block;
                continue;
            }
            // Read the whole original cell, even for a single damaged pixel.
            const x0 = @max(bx, cells.left);
            const x1 = @min(bx + block, cells.right);
            const width: usize = @intCast(x1 - x0);
            const count = width * @as(usize, @intCast(y1 - y0));
            const Wide = @Vector(4, u64);
            var sums: Wide = @splat(0);
            var pair: MosaicPair = @splat(0);
            var sy = y0;
            while (sy < y1) : (sy += 1) {
                const p = src.pixel_ptr(x0, sy);
                var i: usize = 0;
                while (i < width) {
                    const limit = @min(i + 256, width);
                    while (i + 8 <= limit) : (i += 8) {
                        inline for (0..4) |j| pair += mosaic_pair(p + i + 2 * j);
                    }
                    while (i + 2 <= limit) : (i += 2) pair += mosaic_pair(p + i);
                    if (i < limit) {
                        const tail: @Vector(8, u8) = @bitCast(@as(u64, p[i]));
                        pair += @as(MosaicPair, tail);
                        i += 1;
                    }
                    // Keep small cells in the same lanes across all rows.
                    if (count > 256) {
                        sums += @as(Wide, mosaic_sum(pair));
                        pair = @splat(0);
                    }
                }
            }
            sums += @as(Wide, mosaic_sum(pair));
            const avg = if (count == square and inv != 0) mosaic_color(sums, inv) else pixel.pack_bgra(
                @intCast(sums[2] / count),
                @intCast(sums[1] / count),
                @intCast(sums[0] / count),
                255,
            );
            const left = @max(x0, r.left);
            const span_u: usize = @intCast(@min(x1, r.right) - left);
            var dy: i32 = @max(y0, r.top);
            while (dy < @min(y1, r.bottom)) : (dy += 1) {
                pixel.fill_solid_span(dst.pixel_ptr(left, dy), span_u, avg);
            }
        }
    }
}

// Fill area with deterministic grayscale random mosaic blocks tied to seed.
pub fn draw_random_mosaic(dst: *const Surface, area: Rect, block_size: i32, seed: u32) void {
    const r = area.intersect(dst.clip);
    if (r.is_empty()) return;

    const block: u32 = @intCast(@max(block_size, 2));
    var y: i32 = r.top;
    while (y < r.bottom) {
        const dy: u32 = @intCast(y - area.top);
        const row_idx = dy / block;
        const rem_h: i32 = @intCast(block - (dy % block));
        const step_h = @min(rem_h, r.bottom - y);

        var x: i32 = r.left;
        const first_line = dst.pixel_ptr(r.left, y);
        while (x < r.right) {
            const dx: u32 = @intCast(x - area.left);
            const col_idx = dx / block;
            const rem_w: i32 = @intCast(block - (dx % block));
            const step_w = @min(rem_w, r.right - x);

            var h: u32 = (row_idx *% 0x9E3779B9 +% col_idx *% 0x85EBCA6B) *% (2 *% seed +% 1);
            h ^= h >> 16;
            h *%= 0x7FEB352D;
            h ^= h >> 15;
            h *%= 0x846CA68B;
            const tone: u32 = ((h >> 25) +% seed *% 73) & 127;
            const px_val: u32 = 0xFF000000 | ((64 + tone) * 0x010101);

            const col_off: usize = @intCast(x - r.left);
            pixel.fill_solid_span(first_line + col_off, @intCast(step_w), px_val);
            x += step_w;
        }

        // Replicate the completed block row downwards using fast memcpy.
        const row_pixels: usize = @intCast(r.right - r.left);
        var dup: i32 = 1;
        while (dup < step_h) : (dup += 1) {
            const dst_line = dst.pixel_ptr(r.left, y + dup);
            @memcpy(dst_line[0..row_pixels], first_line[0..row_pixels]);
        }
        y += step_h;
    }
}

// Blit an 8-bit OS-rasterized glyph alpha mask onto the surface using SIMD blend.
pub fn draw_alpha_mask(
    surf: *const Surface,
    x: i32,
    y: i32,
    alpha_buf: [*]const u8,
    width: i32,
    height: i32,
    stride_bytes: i32,
    color_rgb: u32,
    alpha: u8,
) void {
    const area = (Rect{ .left = x, .top = y, .right = x + width, .bottom = y + height }).intersect(surf.clip);
    if (area.is_empty() or alpha == 0) return;

    const span_w: usize = @intCast(area.right - area.left);
    const src_x_off: usize = @intCast(area.left - x);
    const stride_u: usize = @intCast(stride_bytes);

    var row: i32 = area.top;
    while (row < area.bottom) : (row += 1) {
        const src_y: usize = @intCast(row - y);
        const mask_ptr = alpha_buf + src_y * stride_u + src_x_off;
        pixel.blend_mask_span(surf.pixel_ptr(area.left, row), mask_ptr, span_w, color_rgb, alpha);
    }
}

// Blit an opaque BGRA buffer (e.g. ClearType text rendered by GDI) onto the surface.
pub fn draw_bgra(
    surf: *const Surface,
    x: i32,
    y: i32,
    buf: [*]const u8,
    width: i32,
    height: i32,
    stride_bytes: i32,
) void {
    const area = (Rect{ .left = x, .top = y, .right = x + width, .bottom = y + height }).intersect(surf.clip);
    if (area.is_empty()) return;

    const span_w: usize = @intCast(area.right - area.left);
    const src_x_off: usize = @intCast(area.left - x);
    const stride_u: usize = @intCast(stride_bytes);

    var row: i32 = area.top;
    while (row < area.bottom) : (row += 1) {
        const src_y: usize = @intCast(row - y);
        const src = buf + src_y * stride_u + src_x_off * 4;
        const dst = surf.pixel_ptr(area.left, row);
        var i: usize = 0;
        while (i < span_w) : (i += 1) {
            // GDI ClearType output is fully opaque (background pre-filled).
            // Memory layout is BGRA, matching color_to_bgra's u32 packing.
            const b = src[i * 4];
            const g = src[i * 4 + 1];
            const r = src[i * 4 + 2];
            const rgb: u32 = (@as(u32, r) << 16) | (@as(u32, g) << 8) | @as(u32, b);
            dst[i] = 0xFF000000 | rgb;
        }
    }
}

// Blit an opaque BGRA buffer (e.g. ClearType text) at a global alpha.
pub fn draw_bgra_alpha(
    surf: *const Surface,
    x: i32,
    y: i32,
    buf: [*]const u8,
    width: i32,
    height: i32,
    stride_bytes: i32,
    alpha: u8,
) void {
    if (alpha == 255) return draw_bgra(surf, x, y, buf, width, height, stride_bytes);
    const area = (Rect{ .left = x, .top = y, .right = x + width, .bottom = y + height }).intersect(surf.clip);
    if (area.is_empty() or alpha == 0) return;
    const span_w: usize = @intCast(area.right - area.left);
    const src_x_off: usize = @intCast(area.left - x);
    const stride_u: usize = @intCast(stride_bytes);
    const a: u32 = alpha;
    const inv: u32 = 255 - a;
    var row: i32 = area.top;
    while (row < area.bottom) : (row += 1) {
        const src_y: usize = @intCast(row - y);
        const src = buf + src_y * stride_u + src_x_off * 4;
        const dst = surf.pixel_ptr(area.left, row);
        var i: usize = 0;
        while (i < span_w) : (i += 1) {
            const d = dst[i];
            const sb = src[i * 4];
            const sg = src[i * 4 + 1];
            const sr = src[i * 4 + 2];
            const sa = src[i * 4 + 3];
            const ob = (@as(u32, sb) * a + (d & 0xFF) * inv + 127) / 255;
            const og = (@as(u32, sg) * a + ((d >> 8) & 0xFF) * inv + 127) / 255;
            const or_ = (@as(u32, sr) * a + ((d >> 16) & 0xFF) * inv + 127) / 255;
            const oa = (@as(u32, sa) * a + ((d >> 24) & 0xFF) * inv + 127) / 255;
            dst[i] = (oa << 24) | (or_ << 16) | (og << 8) | ob;
        }
    }
}

// Expand a glyph mask by a disk, taking the maximum coverage instead of
// repeatedly compositing edges. Only one clipped scanline needs scratch space.
pub fn draw_text_outline(dst: *const Surface, x: i32, y: i32, mask: [*]const u8, width: i32, height: i32, radius: i32, rgb: u32, alpha: u8) void {
    const region = (Rect{ .left = x, .top = y, .right = x + width, .bottom = y + height }).inflate(radius).intersect(dst.clip);
    if (region.is_empty()) return;
    var row: [1024]u8 = undefined;
    var top = region.top;
    while (top < region.bottom) : (top += 1) {
        var left = region.left;
        while (left < region.right) {
            const right = @min(region.right, left + @as(i32, row.len));
            const n: usize = @intCast(right - left);
            @memset(row[0..n], 0);
            var dy = @max(-radius, top - y - height + 1);
            while (dy <= @min(radius, top - y)) : (dy += 1) {
                const src = mask + @as(usize, @intCast((top - y - dy) * width));
                const half: i32 = @intFromFloat(@sqrt(@as(f32, @floatFromInt(radius * radius - dy * dy + @divTrunc(radius, 2)))));
                var dx = -half;
                while (dx <= half) : (dx += 1) {
                    const from = @max(left, x + dx);
                    const to = @min(right, x + dx + width);
                    if (from >= to) continue;
                    const a = src + @as(usize, @intCast(from - x - dx));
                    const b = row[@intCast(from - left)..@intCast(to - left)];
                    var i: usize = 0;
                    while (i + 16 <= b.len) : (i += 16) {
                        const v: @Vector(16, u8) = a[i..][0..16].*;
                        b[i..][0..16].* = @max(v, @as(@Vector(16, u8), b[i..][0..16].*));
                    }
                    while (i < b.len) : (i += 1) b[i] = @max(b[i], a[i]);
                }
            }
            pixel.blend_mask_span(dst.pixel_ptr(left, top), &row, n, rgb, alpha);
            left = right;
        }
    }
}

// Draw a solid (0), dashed (1), or dotted (2) anti-aliased line segment.
pub fn draw_styled_line(
    surf: *const Surface,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    stroke_width: f32,
    color_rgb: u32,
    alpha: u8,
    style: u8,
) void {
    if (style == 0) {
        draw_line(surf, x0, y0, x1, y1, stroke_width, color_rgb, alpha);
        return;
    }
    patterned_line(surf, x0, y0, x1, y1, stroke_width, stroke_width, color_rgb, alpha, style);
}

// Distribute an integral number of intervals between the endpoints. A tapered
// arrow interpolates its pen width along the same path as the toolbar preview.
fn pattern_count(length: f32, width: f32, style: u8) f32 {
    const spacing = if (style == 2) @max(3, width * 2.5) else @max(8, width * 6);
    return @round(length / spacing);
}

pub fn patterned_line(surf: *const Surface, x0: f32, y0: f32, x1: f32, y1: f32, w0: f32, w1: f32, color: u32, alpha: u8, style: u8) void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const length = @sqrt(dx * dx + dy * dy);
    const width = @max(w0, w1);
    const dotted = style == 2;
    const count: usize = @intFromFloat(pattern_count(length, width, style));
    if (count == 0) {
        if (dotted) draw_disc(surf, (x0 + x1) * 0.5, (y0 + y1) * 0.5, width * 0.5, color, alpha) else draw_line(surf, x0, y0, x1, y1, width, color, alpha);
        return;
    }
    const step = 1 / @as(f32, @floatFromInt(count));
    for (0..count + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) * step;
        const pen = w0 + (w1 - w0) * t;
        if (dotted) {
            draw_disc(surf, x0 + dx * t, y0 + dy * t, pen * 0.5, color, alpha);
        } else {
            const a = @max(0, t - step * 0.25);
            const b = @min(1, t + step * 0.25);
            draw_line(surf, x0 + dx * a, y0 + dy * a, x0 + dx * b, y0 + dy * b, pen, color, alpha);
        }
    }
}

// Fill an anti-aliased solid ellipse (used for solid and bordered-fill ellipses).
pub fn fill_ellipse(
    surf: *const Surface,
    cx: f32,
    cy: f32,
    rx: f32,
    ry: f32,
    color_rgb: u32,
    alpha: u8,
) void {
    if (rx <= 0.5 or ry <= 0.5 or alpha == 0) return;

    const bounds = (Rect{
        .left = @intFromFloat(@floor(cx - rx - 1.5)),
        .top = @intFromFloat(@floor(cy - ry - 1.5)),
        .right = @intFromFloat(@ceil(cx + rx + 1.5)),
        .bottom = @intFromFloat(@ceil(cy + ry + 1.5)),
    }).intersect(surf.clip);
    if (bounds.is_empty()) return;

    const span_w: usize = @intCast(bounds.right - bounds.left);
    if (span_w > MAX_SCAN_WIDTH) return;

    const inv_rx2 = 1.0 / (rx * rx);
    const inv_ry2 = 1.0 / (ry * ry);
    var mask_row: [MAX_SCAN_WIDTH]u8 = undefined;

    var y: i32 = bounds.top;
    while (y < bounds.bottom) : (y += 1) {
        const dy = (@as(f32, @floatFromInt(y)) + 0.5) - cy;
        const dy2_term = dy * dy * inv_ry2;
        const gy = 2.0 * dy * inv_ry2;

        var x: i32 = bounds.left;
        while (x < bounds.right) : (x += 1) {
            const dx = (@as(f32, @floatFromInt(x)) + 0.5) - cx;
            const f = dx * dx * inv_rx2 + dy2_term - 1.0;
            const gx = 2.0 * dx * inv_rx2;
            const grad = @sqrt(gx * gx + gy * gy);
            // At the exact center of an odd-sized ellipse the gradient is zero.
            const signed_dist = if (grad > 1e-6) f / grad else if (f < 0) @as(f32, -1) else 1;
            const cov = @min(@max(0.5 - signed_dist, 0.0), 1.0);
            mask_row[@intCast(x - bounds.left)] = @intFromFloat(cov * 255.0 + 0.5);
        }
        pixel.blend_mask_span(surf.pixel_ptr(bounds.left, y), &mask_row, span_w, color_rgb, alpha);
    }
}

// Compute the 10 alternating outer/inner vertices of a 5-pointed star inside rect.
pub fn star_vertices(area: Rect, out_xy: *[20]f32) void {
    const cx = @as(f32, @floatFromInt(area.left + area.right)) * 0.5;
    const cy = @as(f32, @floatFromInt(area.top + area.bottom)) * 0.5;
    const rx = @as(f32, @floatFromInt(area.width())) * 0.5;
    const ry = @as(f32, @floatFromInt(area.height())) * 0.5;
    const inner_ratio: f32 = 0.38196602;

    for (0..10) |i| {
        const angle: f32 = -std.math.pi * 0.5 + @as(f32, @floatFromInt(i)) * (std.math.pi / 5.0);
        const scale: f32 = if ((i & 1) == 0) 1.0 else inner_ratio;
        out_xy[i * 2] = cx + @cos(angle) * rx * scale;
        out_xy[i * 2 + 1] = cy + @sin(angle) * ry * scale;
    }
}

// Count the same four horizontal subpixel samples as the even-odd
// point test, but solve the ten edges only once per subscanline.
fn star_row(verts: *const [20]f32, left: i32, py: f32, hits: []u8) void {
    var cuts: [10]i32 = undefined;
    var n: usize = 0;
    var j: usize = 9;
    for (0..10) |i| {
        const xi = verts[i * 2];
        const yi = verts[i * 2 + 1];
        const xj = verts[j * 2];
        const yj = verts[j * 2 + 1];
        if ((yi > py) != (yj > py)) {
            const x = xi + (py - yi) * (xj - xi) / (yj - yi);
            const cut = std.math.clamp(ceil_i32(x * 4 - 0.5) - left * 4, 0, @as(i32, @intCast(hits.len)) * 4);
            var k = n;
            while (k > 0 and cuts[k - 1] > cut) : (k -= 1) cuts[k] = cuts[k - 1];
            cuts[k] = cut;
            n += 1;
        }
        j = i;
    }
    var k: usize = 0;
    while (k + 1 < n) : (k += 2) {
        var x = cuts[k];
        while (x < cuts[k + 1]) {
            const next = @min((x | 3) + 1, cuts[k + 1]);
            hits[@intCast(x >> 2)] += @intCast(next - x);
            x = next;
        }
    }
}

// Draw a 5-pointed star supporting outline (0), solid fill (1), and bordered fill (2).
pub fn draw_star(
    surf: *const Surface,
    area: Rect,
    stroke_width: f32,
    fill_color: u32,
    stroke_color: u32,
    alpha: u8,
    fill_mode: u8,
) void {
    if (area.width() < 4 or area.height() < 4 or alpha == 0) return;
    var verts: [20]f32 = undefined;
    star_vertices(area, &verts);

    if (fill_mode == 1 or fill_mode == 2) {
        // Single-pass 4x4 supersampled even-odd polygon fill (zero internal triangle seams).
        const bounds = (Rect{ .left = area.left - 1, .top = area.top - 1, .right = area.right + 1, .bottom = area.bottom + 1 }).intersect(surf.clip);
        if (!bounds.is_empty()) {
            var cov_buf: [MAX_SCAN_WIDTH]u8 = undefined;
            const span_w: usize = @min(@as(usize, @intCast(bounds.right - bounds.left)), MAX_SCAN_WIDTH);
            const sub = [_]f32{ 0.125, 0.375, 0.625, 0.875 };

            var y: i32 = bounds.top;
            while (y < bounds.bottom) : (y += 1) {
                const yf: f32 = @floatFromInt(y);
                const coverage_row = cov_buf[0..span_w];
                @memset(coverage_row, 0);
                for (sub) |sy| star_row(&verts, bounds.left, yf + sy, coverage_row);
                for (coverage_row) |*v| v.* = @intCast((@as(u16, v.*) * 255 + 8) >> 4);
                pixel.blend_mask_span(surf.pixel_ptr(bounds.left, y), &cov_buf, span_w, fill_color, alpha);
            }
        }
    }

    if (fill_mode == 0 or fill_mode == 2) {
        var closed: [22]f32 = undefined;
        @memcpy(closed[0..20], &verts);
        closed[20] = verts[0];
        closed[21] = verts[1];
        draw_polyline(surf, &closed, stroke_width, stroke_color, alpha, false);
    }
}

// The destination is an overlay or a separate export image. Always sample
// the frozen original and advance an integer phase instead of dividing per pixel.
pub fn draw_lens(dst: *const Surface, src: *const Surface, sample: Rect, display: Rect, border: i32, color: u32) void {
    if (sample.is_empty() or !sample.intersect(src.clip).equals(sample)) return;
    draw_frame(dst, sample, border, color, 255);
    const clip = display.intersect(dst.clip);
    if (clip.is_empty()) return;
    const first = (clip.left - display.left) * sample.width();
    var y = clip.top;
    while (y < clip.bottom) : (y += 1) {
        const sy = sample.top + @divTrunc((y - display.top) * sample.height(), display.height());
        const in = src.pixel_ptr(sample.left, sy);
        const out = dst.pixel_ptr(clip.left, y);
        var x: usize = @intCast(@divTrunc(first, display.width()));
        var phase = @mod(first, display.width());
        for (0..@intCast(clip.width())) |i| {
            out[i] = in[x] | 0xff000000;
            phase += sample.width();
            if (phase >= display.width()) {
                x += 1;
                phase -= display.width();
            }
        }
    }
    draw_frame(dst, display, border, color, 255);
}

// Match the 1.x dim layer (144/256 brightness) in both preview and export.
pub const spotlight_alpha: u8 = 112;

// Reuse one mask until a hole starts or ends. Each pixel is dimmed at most
// once, regardless of overlap, the number of holes or the display width.
pub fn draw_spotlight(surf: *const Surface, holes: anytype) void {
    const clip = surf.clip;
    var mask: [MAX_SCAN_WIDTH]u8 = undefined;
    var x = clip.left;
    while (x < clip.right) {
        const right = @min(x + @as(i32, mask.len), clip.right);
        const n: usize = @intCast(right - x);
        var y = clip.top;
        while (y < clip.bottom) {
            var bottom = clip.bottom;
            @memset(mask[0..n], 255);
            var it = holes;
            while (it.next()) |hole| {
                const l = @max(x, hole.left);
                const r = @min(right, hole.right);
                if (l >= r or hole.bottom <= y) continue;
                if (hole.top > y) {
                    bottom = @min(bottom, hole.top);
                } else {
                    @memset(mask[@intCast(l - x)..@intCast(r - x)], 0);
                    bottom = @min(bottom, hole.bottom);
                }
            }
            while (y < bottom) : (y += 1) {
                pixel.blend_mask_span(surf.pixel_ptr(x, y), &mask, n, 0, spotlight_alpha);
            }
        }
        x = right;
    }
}

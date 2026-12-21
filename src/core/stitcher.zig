//
// stitcher.zig
//
// Bidirectional scrolling long-screenshot stitcher using 8-strip SIMD row hashing.
//

const std = @import("std");
const Pages = @import("stitch_pages.zig").Pages;
const pixel = @import("pixel.zig");

pub const STRIP_COUNT = 8;
pub const MAX_CANVAS_ROWS = 32000;
pub const MAX_CANVAS_PIXELS = 40_000_000;

const HashSlot = struct {
    key: u32 = 0,
    // Canvas coordinates stay within +/- 32000. Four matches are already common.
    count: u16 = 0,
    rows: [3]i16 = .{ 0, 0, 0 },
};

// Incremental row-matching stitcher for scrolling captures.
pub const Stitcher = struct {
    allocator: std.mem.Allocator,
    width: usize,
    height: usize,
    max_rows: usize,
    strip_width: usize,
    pages: Pages,
    canvas: []u32,
    canvas_hashes: []u32,
    scratch: []u32,
    frame_hashes: []u32,
    prev_hashes: []u32,
    table: []HashSlot,
    votes: []u32,
    origin_row: i32,
    top_row: i32 = 0,
    bottom_row: i32 = 0,
    last_pos: i32 = 0,
    // A newly exposed band may still be waiting for its first paint.
    pending_rows: i32 = 0,
    edge_step: i32 = 0,
    paint_revision: u8 = 0,
    started: bool = false,
    lost: bool = false,
    partial: bool = false,
    full: bool = false,

    // Allocate stitcher buffers for frames of (width x height) pixels.
    pub fn init(allocator: std.mem.Allocator, width: usize, height: usize) !Stitcher {
        if (width < 16 or height < 16) return error.FrameTooSmall;

        const cap_rows = @min(MAX_CANVAS_ROWS, MAX_CANVAS_PIXELS / width);
        if (height > cap_rows) return error.FrameTooLarge;

        var table_size: usize = 1024;
        while (table_size < height * STRIP_COUNT * 6) table_size *= 2;

        const pages = try Pages.init(width, STRIP_COUNT, height, cap_rows);
        errdefer pages.deinit();
        const table = try allocator.alloc(HashSlot, table_size);
        errdefer allocator.free(table);
        // Two alternating frames and a histogram share a fixed-size buffer.
        const count = height * STRIP_COUNT;
        const scratch = try allocator.alloc(u32, count * 2 + height * 2 + 1);

        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .max_rows = pages.offset + height,
            .strip_width = (width + STRIP_COUNT - 1) / STRIP_COUNT,
            .pages = pages,
            .canvas = pages.pixels[pages.offset * width ..][0 .. height * width],
            .canvas_hashes = pages.hashes[pages.offset * STRIP_COUNT ..][0..count],
            .scratch = scratch,
            .frame_hashes = scratch[0..count],
            .prev_hashes = scratch[count..][0..count],
            .votes = scratch[count * 2 ..],
            .table = table,
            .origin_row = 0,
        };
    }

    // Release all stitcher buffers.
    pub fn deinit(self: *Stitcher) void {
        self.pages.deinit();
        self.allocator.free(self.scratch);
        self.allocator.free(self.table);
    }

    // The editor displays the active slice but owns its entire mapping.
    pub fn take_canvas(self: *Stitcher) []u32 {
        defer self.pages.pixels = &.{};
        return self.pages.pixels;
    }

    // Return total stitched height in rows so far.
    pub fn total_rows(self: *const Stitcher) usize {
        if (!self.started) return 0;
        return @intCast(self.bottom_row - self.top_row);
    }

    // Return a slice pointing to the stitched canvas rows [top_row..bottom_row).
    pub fn result_pixels(self: *const Stitcher) []const u32 {
        if (!self.started) return &.{};
        const start_row: usize = @intCast(self.origin_row + self.top_row);
        const rows = self.total_rows();
        return self.canvas[start_row * self.width .. (start_row + rows) * self.width];
    }

    // Hash all strips of a captured frame using the active CPU ASM hash kernel.
    fn hash_frame(self: *Stitcher, frame: [*]const u32, stride_pixels: usize) void {
        for (0..self.height) |y| {
            const row = frame + y * stride_pixels;
            const out = self.frame_hashes[y * STRIP_COUNT ..];
            for (0..STRIP_COUNT) |s| {
                const x = s * (self.width - self.strip_width) / (STRIP_COUNT - 1);
                out[s] = pixel.row_hash_strip(row + x, self.strip_width);
            }
        }
    }

    fn store_rows(self: *Stitcher, frame: [*]const u32, stride: usize, pos: i32, start: usize, end: usize) void {
        const first: usize = @intCast(self.origin_row + pos + @as(i32, @intCast(start)));
        const dest = self.canvas[first * self.width ..];
        for (start..end, 0..) |src, dst| {
            @memcpy(dest[dst * self.width ..][0..self.width], frame[src * stride ..][0..self.width]);
        }
        const hashes = self.frame_hashes[start * STRIP_COUNT .. end * STRIP_COUNT];
        @memcpy(self.canvas_hashes[first * STRIP_COUNT ..][0..hashes.len], hashes);
    }

    // A stationary page header or footer must only appear once in the result.
    fn fixed_rows(self: *const Stitcher, bottom: bool, limit: usize) usize {
        for (0..limit) |i| {
            const row = if (bottom) self.height - 1 - i else i;
            const off = row * STRIP_COUNT;
            if (!std.mem.eql(u32, self.frame_hashes[off..][0..STRIP_COUNT], self.prev_hashes[off..][0..STRIP_COUNT])) return i;
        }
        return limit;
    }

    // Extend either end without moving or copying the existing image.
    fn reserve_rows(self: *Stitcher, top: i32, bottom: i32) !void {
        const rows: usize = @intCast(bottom - top);
        if (rows > self.max_rows) return error.CanvasFull;

        const start = self.pages.offset - @abs(top);
        const first = if (top < self.top_row) start else self.pages.offset + @as(usize, @intCast(self.bottom_row));
        if (!self.pages.extend(self.width, STRIP_COUNT, first, rows - self.total_rows())) return error.CanvasFull;

        self.canvas = self.pages.pixels[start * self.width ..][0 .. rows * self.width];
        self.canvas_hashes = self.pages.hashes[start * STRIP_COUNT ..][0 .. rows * STRIP_COUNT];
        self.origin_row = -top;
    }

    fn dominant_color(row: []const u32, color: u32) bool {
        var count: usize = 0;
        for (row) |v| count += @intFromBool(v == color);
        return count >= row.len / 2;
    }

    // A browser may fill one tile before its neighbours. Check the actual
    // changed span so a partial paint can fill a flat patch but not erase ink.
    fn flat_patch(before: []const u32, after: []const u32, background: u32, solid: bool, edge_fill: bool) bool {
        var left: usize = 0;
        var right = before.len;
        while (left < right and before[left] == after[left]) left += 1;
        if (left == right) return false;
        while (before[right - 1] == after[right - 1]) right -= 1;
        const color = before[left];
        // Treat the surrounding pixels as the local background. A page
        // may have a border or side panel of an entirely different color.
        const outer = left == 0 or right == before.len;
        if (std.mem.allEqual(u32, after[left..right], after[left])) {
            if (!outer and before[left - 1] != color and before[right] != color) return false;
            // Only a flat band can change its whole background. Keep small
            // independent lines and blocks from being cleared by a blank tile.
            if (left == 0 and right == before.len) return solid and after[0] == background;
            if (std.mem.allEqual(u32, after, after[left])) {
                if (outer and !edge_fill) return false;
                if (!std.mem.allEqual(u32, before[left..right], color)) return false;
            }
            if (!outer and !solid and color != before[0] and color != before[before.len - 1] and
                !dominant_color(before, color)) return false;
        }
        // Two late tiles can have already painted text between them.
        for (before[left..right], after[left..right]) |a, b| {
            if (a != b and a != color) return false;
        }
        return true;
    }

    // A desktop read may straddle two paints. A single transition
    // between their exact pixels is not a stationary header or footer.
    fn split_row(raw: []const u32, old: []const u32, moved: []const u32) bool {
        var last: u32 = 0;
        var runs: u32 = 0;
        for (raw, old, moved) |v, a, b| {
            if (v == a and a == b) continue;
            const side: u32 = if (v == a) 1 else if (v == b) 2 else return false;
            if (side != last) {
                runs += 1;
                last = side;
                if (runs > 2) return false;
            }
        }
        return runs == 2;
    }

    // Check both paint directions. A stationary header or footer may also
    // contain matching icons, so confirm the motion on adjacent rows.
    fn mixed_edge(self: *const Stitcher, frame: [*]const u32, stride: usize, fixed: usize, bottom: bool, delta: i32) bool {
        if (fixed < 4) return false;
        const n = 3;
        const h: i32 = @intCast(self.height);
        const y: i32 = @intCast(if (bottom) self.height - fixed - 1 else fixed);
        const first = if (bottom) y - n else y + 1;
        const prior = first + delta;
        if (y + delta < 0 or y + delta >= h or @min(first, prior) < 0 or @max(first, prior) + n > h) return false;
        const a = self.frame_hashes[@as(usize, @intCast(first)) * STRIP_COUNT ..][0 .. n * STRIP_COUNT];
        const b = self.prev_hashes[@as(usize, @intCast(prior)) * STRIP_COUNT ..][0 .. n * STRIP_COUNT];
        if (!std.mem.eql(u32, a, b) or std.mem.allEqual(u32, b, b[0])) return false;

        const row = self.origin_row + self.last_pos + y;
        const old = @as(usize, @intCast(row)) * self.width;
        const moved = @as(usize, @intCast(row + delta)) * self.width;
        const raw = frame[@as(usize, @intCast(y)) * stride ..][0..self.width];
        return split_row(raw, self.canvas[old..][0..self.width], self.canvas[moved..][0..self.width]);
    }

    // A matched scroll gives us an offset. At rest, first prove that the
    // overlap outside the new band has not moved since the last capture.
    fn repair_edge(self: *Stitcher, frame: [*]const u32, stride: usize, pos: i32, top: usize, bottom: usize) bool {
        const h: i32 = @intCast(self.height);
        const count = self.pending_rows;
        if (count == 0) return false;
        const first = @max(pos, self.top_row) + @as(i32, @intCast(top));
        const last = @min(pos + h, self.bottom_row) - @as(i32, @intCast(bottom));
        const start = if (count > 0) @max(first, self.bottom_row - count) else first;
        const end = if (count < 0) @min(last, self.top_row - count) else last;
        if (end <= start) return false;
        if (pos == self.last_pos) {
            const anchor = if (count > 0) pos else end;
            const stable = if (count > 0) start - pos else pos + h - end;
            if (stable < 4) return false;
            const len = @as(usize, @intCast(stable)) * STRIP_COUNT;
            const offset = @as(usize, @intCast(anchor - pos)) * STRIP_COUNT;
            const saved = @as(usize, @intCast(anchor + self.origin_row)) * STRIP_COUNT;
            const overlap = self.frame_hashes[offset..][0..len];
            for (overlap, self.prev_hashes[offset..][0..len], self.canvas_hashes[saved..][0..len]) |now, prev, canvas| {
                if (now != prev and now != canvas) return false;
            }

            // A desktop read can straddle a repaint. If the apparently
            // stationary end now completes the same motion, replace the
            // split row and the stale tail without counting a second scroll.
            const step = self.edge_step;
            const from = if (step > 0) start + step - pos else 0;
            const to = if (step > 0) h else end + step - pos;
            if (step != 0 and from < to) {
                var matches: usize = 0;
                var line = from;
                while (line < to) : (line += 1) {
                    const a = @as(usize, @intCast(line)) * STRIP_COUNT;
                    const shifted = @as(usize, @intCast(line - step)) * STRIP_COUNT;
                    const old = self.prev_hashes[a..][0..STRIP_COUNT];
                    if (!std.mem.eql(u32, old, self.frame_hashes[shifted..][0..STRIP_COUNT]) or
                        std.mem.eql(u32, old, self.frame_hashes[a..][0..STRIP_COUNT]) or
                        std.mem.allEqual(u32, old[1 .. STRIP_COUNT - 1], old[1])) continue;
                    matches += 1;
                    if (matches < 4) continue;
                    const lo: usize = if (step > 0) @intCast(from - 1) else 0;
                    const hi: usize = if (step > 0) self.height else @intCast(to + 1);
                    self.store_rows(frame, stride, pos, lo, hi);
                    self.paint_revision +%= 1;
                    return true;
                }
            }
        }

        const background = frame[(self.height / 2) * stride + self.width / 2];
        var changed = false;
        var solid_end = start;
        var edge_end = start;
        var row = start;
        while (row < end) : (row += 1) {
            const y: usize = @intCast(row - pos);
            const prev = @as(usize, @intCast(row + self.origin_row)) * STRIP_COUNT;
            const before = self.canvas_hashes[prev..][0..STRIP_COUNT];
            const after = self.frame_hashes[y * STRIP_COUNT ..][0..STRIP_COUNT];
            if (std.mem.eql(u32, before, after)) continue;
            const offset = @as(usize, @intCast(row + self.origin_row)) * self.width;
            // Only a band, not a thin rule, may change to a solid background.
            if (row >= solid_end and std.mem.allEqual(u32, before, before[0])) {
                var to = row + 1;
                while (to < end) : (to += 1) {
                    const at = prev + @as(usize, @intCast(to - row)) * STRIP_COUNT;
                    if (!std.mem.eql(u32, before, self.canvas_hashes[at..][0..STRIP_COUNT])) break;
                }
                if (to - row >= 4) solid_end = to;
            }
            const pixels = self.canvas[offset..][0..self.width];
            const incoming = frame[y * stride ..][0..self.width];
            if (row >= edge_end and (pixels[0] != incoming[0] or pixels[self.width - 1] != incoming[self.width - 1])) {
                const edge = if (pixels[0] != incoming[0]) @as(usize, 0) else self.width - 1;
                var to = row + 1;
                while (to < end and self.canvas[offset + @as(usize, @intCast(to - row)) * self.width + edge] == pixels[edge]) to += 1;
                if (to - row >= 4) edge_end = to;
            }
            if (flat_patch(pixels, incoming, background, row < solid_end, row < edge_end)) {
                self.store_rows(frame, stride, pos, y, y + 1);
                changed = true;
            }
        }
        if (changed) self.paint_revision +%= 1;
        return changed;
    }

    fn hash_slot(table: []HashSlot, strip: usize, key: u32) *HashSlot {
        const mask = table.len - 1;
        var i = (@as(usize, key) ^ (strip *% 0x9E3779B9)) & mask;
        while (table[i].count != 0 and table[i].key != key) i = (i + 1) & mask;
        return &table[i];
    }

    // Solid cells may repeat every strip for dozens of rows. Index their
    // boundaries once, reusing the existing row hashes and vote buffers.
    fn boundary(hashes: []const u32, y: usize) ?u32 {
        const start = (y - 1) * STRIP_COUNT;
        const pair = hashes[start..][0 .. STRIP_COUNT * 2];
        if (std.mem.eql(u32, pair[0..STRIP_COUNT], pair[STRIP_COUNT..])) return null;
        var key: u32 = 0;
        for (pair) |value| key = (key ^ value) *% 16777619;
        return key;
    }

    fn match_boundaries(self: *Stitcher, top: usize, bottom: usize) ?i32 {
        var len: usize = 32;
        while (len < self.height * 2) len *= 2;
        const table = self.table[0..len];
        @memset(table, .{});
        @memset(self.votes, 0);
        for (top + 1..self.height - bottom) |y| {
            const key = boundary(self.prev_hashes, y) orelse continue;
            const slot = hash_slot(table, 0, key);
            slot.key = key;
            if (slot.count < slot.rows.len) slot.rows[slot.count] = @intCast(y);
            slot.count += 1;
        }
        var peak: u32 = 0;
        for (top + 1..self.height - bottom) |y| {
            const key = boundary(self.frame_hashes, y) orelse continue;
            if (key == boundary(self.prev_hashes, y)) continue;
            const slot = hash_slot(table, 0, key);
            if (slot.count > slot.rows.len) continue;
            for (slot.rows[0..slot.count]) |prev| {
                const count = &self.votes[self.height - y + @as(usize, @intCast(prev))];
                count.* += 1;
                peak = @max(peak, count.*);
            }
        }
        // Repeated labels often produce two plausible shifts. Keep only
        // a unique verified overlap and bound the work on periodic patterns.
        var candidate: ?i32 = null;
        var checked: usize = 0;
        for (self.votes, 0..) |count, i| {
            if (count < 4 or count * 2 < peak) continue;
            if (checked == 6) return null;
            checked += 1;
            const delta = @as(i32, @intCast(i)) - @as(i32, @intCast(self.height));
            if (!self.aligned(delta, top, bottom)) continue;
            if (candidate != null) return null;
            candidate = delta;
        }
        return candidate;
    }

    // Feed a new captured frame into the stitcher; returns true if matched and merged.
    pub fn feed_frame(self: *Stitcher, frame: [*]const u32, stride_pixels: usize) bool {
        if (self.full or stride_pixels < self.width) return false;
        self.partial = false;
        self.hash_frame(frame, stride_pixels);

        if (!self.started) {
            self.store_rows(frame, stride_pixels, 0, 0, self.height);
            self.top_row = 0;
            self.bottom_row = @intCast(self.height);
            self.last_pos = 0;
            self.started = true;
            std.mem.swap([]u32, &self.prev_hashes, &self.frame_hashes);
            return true;
        }

        // Skip duplicate frames where almost every strip hash is unchanged.
        var unchanged: usize = 0;
        const total_strips = self.height * STRIP_COUNT;
        for (0..total_strips) |i| {
            if (self.frame_hashes[i] == self.prev_hashes[i]) unchanged += 1;
        }
        if (unchanged < total_strips and self.repair_edge(frame, stride_pixels, self.last_pos, 0, 0)) {
            self.lost = false;
            std.mem.swap([]u32, &self.prev_hashes, &self.frame_hashes);
            return true;
        }
        if (total_strips - unchanged < 4) {
            self.lost = false;
            return false;
        }

        const top = self.fixed_rows(false, self.height);
        const bottom = self.fixed_rows(true, self.height - top);
        const moving = self.height - top - bottom;
        const sparse = unchanged * 100 >= total_strips * 98;
        const small = moving <= 256;
        if (!small and !sparse) {
            if (self.match_strips()) |delta| return self.merge_frame(frame, stride_pixels, delta, top, bottom);
        }
        if (self.match_boundaries(top, bottom)) |delta| return self.merge_frame(frame, stride_pixels, delta, top, bottom);
        if (small and !sparse) {
            if (self.match_strips()) |delta| {
                if (self.aligned(delta, top, bottom))
                    return self.merge_frame(frame, stride_pixels, delta, top, bottom);
            }
        }
        self.lost = !sparse;
        return false;
    }

    // On a short selection a repeated label can outvote a single changing
    // digit. Verify the overlap between the fixed bands before extending it.
    fn aligned(self: *const Stitcher, delta: i32, top: usize, bottom: usize) bool {
        const n = self.height - top - bottom;
        const shift = @abs(delta);
        if (shift >= n) return false;
        const a = top + if (delta < 0) shift else 0;
        const b = top + if (delta < 0) 0 else shift;
        // A scroll thumb at the edge moves independently of the document.
        // Only one outer strip can disagree, and it cannot provide evidence.
        var left: usize = 0;
        var right: usize = STRIP_COUNT;
        for (0..n - shift) |i| {
            const after = self.frame_hashes[(a + i) * STRIP_COUNT ..][0..STRIP_COUNT];
            const before = self.prev_hashes[(b + i) * STRIP_COUNT ..][0..STRIP_COUNT];
            if (std.mem.eql(u32, after[left..right], before[left..right])) continue;
            if (left != 0 or right != STRIP_COUNT) return false;
            if (after[0] != before[0]) left = 1 else right -= 1;
            if (!std.mem.eql(u32, after[left..right], before[left..right])) return false;
        }
        var matches: usize = 0;
        for (a + 1..a + n - shift) |i| {
            const prev = self.frame_hashes[(i - 1) * STRIP_COUNT ..][left..right];
            const row = self.frame_hashes[i * STRIP_COUNT ..][left..right];
            if (std.mem.eql(u32, prev, row)) continue;
            matches += 1;
            if (matches == 4) return true;
        }
        return false;
    }

    fn match_strips(self: *Stitcher) ?i32 {
        // Index canvas rows near last_pos in the open-addressed hash table.
        @memset(self.table, .{});
        const h_i32: i32 = @intCast(self.height);
        const search_lo = @max(self.top_row, self.last_pos - h_i32);
        const search_hi = @min(self.bottom_row, self.last_pos + 2 * h_i32);

        var cr: i32 = search_lo;
        while (cr < search_hi) : (cr += 1) {
            const phys: usize = @intCast(self.origin_row + cr);
            const row_h = self.canvas_hashes[phys * STRIP_COUNT ..];
            for (0..STRIP_COUNT) |s| {
                const key = row_h[s];
                const slot = hash_slot(self.table, s, key);
                slot.key = key;
                if (slot.count < slot.rows.len) slot.rows[slot.count] = @intCast(cr);
                slot.count +|= 1;
            }
        }

        // Cast offset votes for rare hashes that moved relative to previous frame.
        @memset(self.votes, 0);
        for (0..self.height) |y| {
            const fy_hashes = self.frame_hashes[y * STRIP_COUNT ..];
            const py_hashes = self.prev_hashes[y * STRIP_COUNT ..];
            for (0..STRIP_COUNT) |s| {
                const key = fy_hashes[s];
                if (key == py_hashes[s]) continue; // Ignore static headers/sidebars.
                const slot = hash_slot(self.table, s, key);
                if (slot.count > slot.rows.len) continue;
                for (slot.rows[0..slot.count]) |row| {
                    const delta = @as(i32, row) - @as(i32, @intCast(y)) - self.last_pos;
                    if (delta >= -h_i32 and delta <= h_i32) self.votes[@intCast(delta + h_i32)] += 1;
                }
            }
        }

        return self.winner();
    }

    fn winner(self: *const Stitcher) ?i32 {
        var best_votes: u32 = 0;
        var second_votes: u32 = 0;
        var best_delta: i32 = 0;
        for (self.votes, 0..) |v, idx| {
            if (v > best_votes) {
                second_votes = best_votes;
                best_votes = v;
                best_delta = @as(i32, @intCast(idx)) - @as(i32, @intCast(self.height));
            } else if (v > second_votes) {
                second_votes = v;
            }
        }

        if (best_votes < 4 or best_votes < second_votes * 2) return null;
        return best_delta;
    }

    fn merge_frame(self: *Stitcher, frame: [*]const u32, stride_pixels: usize, best_delta: i32, top: usize, bottom: usize) bool {
        const h_i32: i32 = @intCast(self.height);
        self.lost = false;
        const new_pos = self.last_pos + best_delta;
        if (best_delta == 0) {
            std.mem.swap([]u32, &self.prev_hashes, &self.frame_hashes);
            return false;
        }
        const new_top = @min(self.top_row, new_pos);
        const new_bottom = @max(self.bottom_row, new_pos + h_i32);
        const added = (new_top - self.top_row) + (new_bottom - self.bottom_row);
        const rows = @abs(added);
        const overlap = self.height - rows;
        // A late strip from the previous frame can briefly seem to undo
        // the last step. It cannot establish motion without any overlap.
        if (best_delta == -self.edge_step and top + bottom + @abs(best_delta) >= self.height) return false;
        if (added != 0) {
            if (top + bottom >= overlap) {
                self.lost = true;
                return false;
            }
            const fixed = if (added < 0) top else bottom;
            self.partial = self.mixed_edge(frame, stride_pixels, fixed, added > 0, best_delta);
            if (self.partial) return false;
            const opposite = if (added < 0) bottom else top;
            const split = self.mixed_edge(frame, stride_pixels, opposite, added < 0, best_delta);
            self.reserve_rows(new_top, new_bottom) catch {
                self.full = true;
                return false;
            };
            const extent: i32 = @intCast(rows + fixed);
            const band = if (added < 0) -extent else extent;
            // The first view can itself be incomplete before the first scroll.
            const pending = self.pending_rows;
            if (pending == 0) self.pending_rows = if (added > 0) h_i32 else -h_i32;
            // Keep the one ambiguous row at the opposite edge. The rest of
            // the overlap may still contain content missing on the first pass.
            const skip_top = top + @as(usize, @intFromBool(split and added > 0));
            const skip_bottom = bottom + @as(usize, @intFromBool(split and added < 0));
            _ = self.repair_edge(frame, stride_pixels, new_pos, skip_top, skip_bottom);
            // Replace only the proven stationary edge. A wider seam can
            // erase existing text while the page is still repainting.
            if (added < 0) {
                self.store_rows(frame, stride_pixels, new_pos, 0, rows + top);
            } else {
                self.store_rows(frame, stride_pixels, new_pos, overlap - bottom, self.height);
            }

            self.pending_rows = band;
            self.edge_step = added;
            // Fast consecutive scrolls can expose adjacent blank bands.
            if (pending != 0 and (pending > 0) == (added > 0) and @abs(pending + added) + 4 <= self.height) {
                const start = if (added < 0) fixed else overlap - fixed;
                const hashes = self.frame_hashes[start * STRIP_COUNT ..][0 .. rows * STRIP_COUNT];
                if (std.mem.allEqual(u32, hashes, hashes[0])) {
                    self.pending_rows = pending + added;
                    self.edge_step = 0;
                }
            }
        } else {
            _ = self.repair_edge(frame, stride_pixels, new_pos, top, bottom);
            self.edge_step = 0;
        }
        self.top_row = new_top;
        self.bottom_row = new_bottom;
        self.last_pos = new_pos;
        std.mem.swap([]u32, &self.prev_hashes, &self.frame_hashes);
        return true;
    }
};

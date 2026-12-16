//
// toolbar.zig
//
// Self-drawn capture UI replicating original sniplite's exact visual design:
// 12-tool toolbar, dynamic property bar, 8 handles, 25x19 magnifier, size badge, tooltip.
//

const std = @import("std");
const types = @import("types.zig");
const pixel = @import("pixel.zig");
const draw = @import("draw.zig");
const icons = @import("icons.zig");
const ui_style = @import("ui_style.zig");
const annotation = @import("annotation.zig");
const config = @import("config.zig");
const Locale = @import("i18n.zig").Locale;

const Rect = types.Rect;
const ToolKind = annotation.ToolKind;

const UiPalette = ui_style.UiPalette;
const px = ui_style.px;
const float = ui_style.float;
const box = ui_style.box;
const surface = ui_style.surface;
const icon = ui_style.icon;

pub const ToolbarButtonId = enum(u8) {
    none = 0,
    tool_rect,
    tool_ellipse,
    tool_line,
    tool_arrow,
    tool_pen,
    tool_marker,
    tool_mosaic,
    tool_text,
    tool_number,
    tool_spot,
    tool_lens,
    tool_star,
    action_undo,
    action_redo,
    action_long,
    action_ocr,
    action_ocr_copy,
    action_rec,
    action_pin,
    action_save,
    action_close,
    action_ok,
};

// Visibility changes the layout. Disabled commands keep their place but
// cannot be invoked by pointer, keyboard or a local integration.
pub const Actions = struct {
    undo: bool,
    redo: bool,
    capture_region: bool,
    platform: *const types.Platform,

    pub fn visible(id: ToolbarButtonId, pin: bool, ocr: bool) bool {
        return switch (id) {
            .none => false,
            .action_long, .action_rec => !pin,
            // Compact the regular capture toolbar: undo/redo/save/pin and
            // copy-text stay reachable through the editor shortcuts, so
            // they get no buttons. Pin editing keeps every action.
            .action_undo, .action_redo, .action_save, .action_pin => pin,
            .action_ocr => ocr,
            .action_ocr_copy => ocr and pin,
            else => true,
        };
    }

    pub fn enabled(self: Actions, id: ToolbarButtonId) bool {
        return switch (id) {
            .none => false,
            .action_undo => self.undo,
            .action_redo => self.redo,
            .action_rec => self.capture_region and self.platform.can_record(),
            .action_long => self.capture_region and self.platform.long_capture_start != null,
            else => true,
        };
    }
};

// Both rows use the same button metrics for painting and hit testing.
pub const PropActionId = enum(u8) {
    none,
    variants,
    outline,
    solid,
    bordered,
    opacity,
    random_mosaic,
    text_bold,
    text_italic,
    text_shadow,
    text_outline,
    bring_front,
    send_back,
    custom_color,
    caption_frame,
    select_font,
    caption_tail,
};

// The command dispatcher and the localized hints share the same bindings.
pub const button_keys = [@backingInt(ToolbarButtonId.action_ok) + 1]config.EditorAction{
    .none, .rect, .ellipse, .line, .arrow,    .pen,    .marker, .mosaic, .text, .number, .spot, .lens, .none,
    .undo, .redo, .long,    .ocr,  .ocr_copy, .record, .pin,    .save,   .none, .copy,
};

// A stationary control keeps its timer even when the pointer moves within it.
// Resolve localized text only when the timer fires.
pub const Hover = struct {
    rect: Rect = .{},
    item: union(enum) {
        none,
        button: ToolbarButtonId,
        size: u8,
        slider,
        action: PropActionId,
        color: u8,
        variant: u8,
    } = .none,

    pub fn button(self: Hover) ToolbarButtonId {
        return if (self.item == .button) self.item.button else .none;
    }

    pub fn property(self: Hover) bool {
        return switch (self.item) {
            .size, .slider, .action, .color => true,
            else => false,
        };
    }

    fn button_label(id: ToolbarButtonId, cfg: *const config.Config, pin: bool, buf: []u8) []const u8 {
        const l = Locale{ .language = cfg.active_language() };
        const action = button_keys[@backingInt(id)];
        const name = switch (id) {
            .tool_star => l.tr(.star),
            .tool_number => l.tr(.number_hint),
            .tool_text => l.tr(.text_hint),
            .action_pin => l.tr(.pin_to_the_screen),
            .action_close => return l.tr(.cancel_esc),
            .action_ok => if (pin) return l.tr(.done_enter) else l.tr(.copy_enter),
            else => l.editor_name(action),
        };
        var key: [32]u8 = undefined;
        const shortcut = cfg.editor_label(action, &key);
        if (shortcut.len == 0) return name;
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ name, if (id == .action_ok) " / " else "  ", shortcut }) catch name;
    }

    pub fn label(self: Hover, cfg: *const config.Config, state: PropBarState, buf: []u8) []const u8 {
        const l = Locale{ .language = cfg.active_language() };
        return switch (self.item) {
            .none => "",
            .button => |id| button_label(id, cfg, state.pin_edit, buf),
            .size => |n| switch (n) {
                0 => l.tr(.thin_wheel_to_change),
                1 => l.tr(.medium_wheel_to_change),
                else => l.tr(.thick_wheel_to_change),
            },
            .slider => blk: {
                if (state.tool == .lens) {
                    if (!state.has_picked) break :blk l.tr(.draw_the_magnified_area_first);
                    if (state.zoom_limit <= 1000) break :blk l.tr(.no_room_for_magnified_view);
                    break :blk zoom_caption(buf, state);
                }
                const drag = l.tr(.drag_or_scroll_to_adjust);
                break :blk std.fmt.bufPrint(buf, "{s}  {d} px", .{ drag, state.size_value() }) catch drag;
            },
            .action => |id| switch (id) {
                .none => "",
                .variants => l.tr(.choose_tool),
                .outline => l.tr(.outline),
                .solid => l.tr(.solid_fill),
                .bordered => l.tr(.fill_with_border_choose_border),
                .opacity => l.tr(.highlighter_opacity),
                .random_mosaic => l.tr(.random_mosaic),
                .text_bold => l.tr(.bold),
                .text_italic => l.tr(.italic),
                .text_shadow => l.tr(.text_shadow),
                .text_outline => l.tr(.text_outline),
                .caption_frame => if (state.tool == .text) l.tr(.text_background) else l.tr(.caption_frame),
                .caption_tail => l.tr(.caption_tail),
                .select_font => blk: {
                    const name = state.font_name(cfg);
                    break :blk std.fmt.bufPrint(buf, "{s}  {s}", .{ l.tr(.select_font), name }) catch name;
                },
                .bring_front => l.tr(.bring_to_front),
                .send_back => l.tr(.send_to_back),
                .custom_color => l.tr(.color_picker),
            },
            .color => |i| std.fmt.bufPrint(buf, "#{s}  {s}", .{ pixel.hex_rgb(cfg.palette[i]), l.tr(.right_click_to_edit) }) catch "",
            .variant => |i| blk: {
                if (i >= state.variant_count()) break :blk "";
                if (state.variant_count() != 9) break :blk button_label(tool_button(state.variant_tool(i)), cfg, false, buf);
                const pattern = switch (i % 3) {
                    0 => l.tr(.solid_line),
                    1 => l.tr(.dashed_line),
                    else => l.tr(.dotted_line),
                };
                if (i < 3) break :blk pattern;
                const arrow = if (i < 6) l.tr(.tapered_arrow) else l.tr(.uniform_width_arrow);
                break :blk std.fmt.bufPrint(buf, "{s}, {s}", .{ arrow, pattern }) catch pattern;
            },
        };
    }
};

pub const Groups = struct {
    shape: ToolKind = .rect,
    brush: ToolKind = .pen,
    stroke: u8 = 0,

    pub fn remember(self: *Groups, tool: ToolKind, pattern: annotation.LineStyle, uniform: bool) void {
        switch (tool) {
            .rect, .ellipse, .star => self.shape = tool,
            .pen, .marker => self.brush = tool,
            .line, .arrow => self.stroke = stroke_index(tool, pattern, uniform),
            else => {},
        }
    }
};

fn stroke_index(tool: ToolKind, pattern: annotation.LineStyle, uniform: bool) u8 {
    const base: u8 = if (tool == .line) 0 else if (uniform) 6 else 3;
    return base + @as(u8, @backingInt(pattern));
}

pub const PropBarState = struct {
    tool: ToolKind = .none,
    groups: Groups = .{},
    show_ocr: bool = true,
    pin_edit: bool = false,
    size_index: u8 = 1,
    custom_size: i32 = 0,
    zoom: i32 = 3000,
    zoom_limit: i32 = 6000,
    color_index: u8 = 0,
    picked_color: u32 = 0,
    custom_color: u32 = 0,
    fill_style: annotation.FillStyle = .outline,
    line_style: annotation.LineStyle = .solid,
    uniform_arrow: bool = false,
    random_mosaic: bool = false,
    marker_alpha: u8 = 230,
    text_style: u8 = 0,
    family: ?[*:0]const u8 = null,
    caption_frame: bool = true,
    caption_tail: bool = true,
    has_picked: bool = false,
    sampling_color: bool = false,
    can_front: bool = false,
    can_back: bool = false,

    fn font_name(self: PropBarState, cfg: *const config.Config) []const u8 {
        return std.mem.span(self.family orelse @import("i18n.zig").native(cfg.active_language(), "System default"));
    }

    pub fn variant_count(self: PropBarState) u8 {
        return switch (self.tool) {
            .rect, .ellipse, .star => 3,
            .line, .arrow => 9,
            .pen, .marker => 2,
            else => 0,
        };
    }

    pub fn variant(self: PropBarState) u8 {
        return switch (self.tool) {
            .ellipse, .marker => 1,
            .star => 2,
            .line, .arrow => stroke_index(self.tool, self.line_style, self.uniform_arrow),
            else => 0,
        };
    }

    pub fn variant_tool(self: PropBarState, index: u8) ToolKind {
        return switch (self.tool) {
            .rect, .ellipse, .star => ([_]ToolKind{ .rect, .ellipse, .star })[index],
            .pen, .marker => if (index == 0) .pen else .marker,
            .line, .arrow => if (index < 3) .line else .arrow,
            else => .none,
        };
    }

    pub fn slider_enabled(self: PropBarState) bool {
        return self.tool != .lens or (self.has_picked and self.zoom_limit > 1000);
    }

    pub fn size_range(self: PropBarState) [2]i32 {
        return switch (self.tool) {
            .lens => .{ 1000, @max(1000, self.zoom_limit) },
            .marker => .{ 1, 96 },
            .text => .{ 6, 144 },
            .number => .{ 4, 64 },
            .mosaic => .{ 2, 64 },
            else => .{ 1, 64 },
        };
    }

    pub fn disabled(self: PropBarState, id: PropActionId) bool {
        return switch (id) {
            .bring_front => !self.can_front,
            .send_back => !self.can_back,
            .caption_tail => !self.caption_frame,
            else => false,
        };
    }

    pub fn size_value(self: PropBarState) i32 {
        if (self.tool == .lens) return @min(self.zoom, @max(1000, self.zoom_limit));
        const a = annotation.Annotation{ .tool = self.tool, .size_index = self.size_index, .custom_size = self.custom_size, .color_rgb = 0 };
        return @intFromFloat(a.effective_stroke_px(1));
    }
};

pub fn decimal_digit(vk: u32) ?u32 {
    return switch (vk) {
        0x30...0x39 => vk - 0x30,
        0x60...0x69 => vk - 0x60,
        else => null,
    };
}

// Inline physical-pixel editor. Keep pending values separate until confirmation.
pub const SizeEditor = struct {
    rect: Rect,
    values: [4]i32,
    field: usize = 0,
    replace: bool = true,

    pub fn open(sel: Rect, screen: Rect, scale: f32) SizeEditor {
        const w = @min(screen.width(), px(372, scale));
        const h = @min(screen.height(), px(38, scale));
        const x = std.math.clamp(sel.left, screen.left, screen.right - w);
        const y = std.math.clamp(sel.top + px(8, scale), screen.top, screen.bottom - h);
        return .{ .rect = box(x, y, w, h), .values = .{ sel.left, sel.top, sel.width(), sel.height() } };
    }

    pub fn value(self: SizeEditor, full: Rect) Rect {
        const w = std.math.clamp(self.values[2], @min(4, full.width()), full.width());
        const h = std.math.clamp(self.values[3], @min(4, full.height()), full.height());
        return box(std.math.clamp(self.values[0], 0, full.width() - w), std.math.clamp(self.values[1], 0, full.height() - h), w, h);
    }

    pub fn item(self: SizeEditor, i: usize) Rect {
        const w = @divTrunc(self.rect.width(), 10);
        const u: i32 = @intCast(if (i < 4) 2 * i else 4 + i);
        return box(self.rect.left + u * w, self.rect.top, if (i < 4) 2 * w else w, self.rect.height());
    }

    pub fn select(self: *SizeEditor, i: usize) void {
        self.field = i % 4;
        self.replace = true;
    }

    pub fn input(self: *SizeEditor, key: types.KeyCode, vk: u32, shift: bool) void {
        const n = &self.values[self.field];
        switch (key) {
            .tab => self.select(self.field + if (shift) @as(usize, 3) else 1),
            .left => self.select(self.field + 3),
            .right => self.select(self.field + 1),
            .up, .down => {
                const step: i32 = if (shift) 10 else 1;
                n.* = std.math.clamp(n.* + if (key == .up) step else -step, 0, 99999);
                self.replace = true;
            },
            .backspace, .delete => {
                n.* = if (self.replace or key == .delete) 0 else @divTrunc(n.*, 10);
                self.replace = false;
            },
            else => {
                const digit = decimal_digit(vk) orelse return;
                n.* = @min(99999, (if (self.replace) 0 else n.* * 10) + @as(i32, @intCast(digit)));
                self.replace = false;
            },
        }
    }

    pub fn render(self: SizeEditor, pixels: []u32, pal: *const UiPalette, scale: f32, platform: *const types.Platform) void {
        const surf = surface(pixels, self.rect, pal);
        const labels = [_]u8{ 'X', 'Y', 'W', 'H' };
        for (self.values, 0..) |n, i| {
            const r = self.item(i);
            if (self.field == i) draw.fill_rect(&surf, r.inflate(-px(4, scale)), pal.sel_bg);
            var buf: [16]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{c} {d}", .{ labels[i], n }) catch continue;
            annotation.render_native_text(&surf, platform, @divTrunc(r.left + r.right, 2), @divTrunc(r.top + r.bottom, 2), 12 * scale, false, label, if (self.field == i) pal.accent_ink else pal.ink, 255, true);
        }
        icon(&surf, self.item(4), 18 * scale, .close, pal.ink);
        icon(&surf, self.item(5), 18 * scale, .ok, pal.ok_green);
    }
};

pub const Popup = struct {
    rect: Rect = .{},
    row: i32 = 0,
    count: u16 = 0,
    rows: u16 = 0,
    first: u16 = 0,
    selected: u16 = 0,
    hover: ?u16 = null,
    grab: ?i32 = null,
    opacity: bool = false,
    families: []const [:0]const u8 = &.{},
    commands: [11]ToolbarButtonId = @splat(.none),

    fn edge(self: *const Popup) i32 {
        return self.rect.right - if (self.rows < self.count) @divTrunc(self.row, 2) else @as(i32, 0);
    }

    fn list(self: *const Popup) ui_style.Rows {
        var bounds = self.rect;
        bounds.right = self.edge();
        return .{ .bounds = bounds, .height = self.row };
    }

    pub fn hit(self: *const Popup, x: i32, y: i32) ?u16 {
        const rows_view = self.list();
        if (!rows_view.bounds.contains(x, y)) return null;
        return self.first + @as(u16, @intCast(rows_view.index(y)));
    }

    pub fn item(self: *const Popup, index: u16) Rect {
        return self.list().item(index - self.first);
    }

    pub fn reveal(self: *Popup, i: u16) void {
        self.first = std.math.clamp(self.first, (i + 1) -| self.rows, i);
    }

    fn thumb(self: *const Popup) Rect {
        const h = self.rect.height();
        const len = @min(h, @max(self.row, @divTrunc(h * self.rows, self.count)));
        const top = @divTrunc((h - len) * self.first, self.count - self.rows);
        return box(self.edge(), self.rect.top + top, self.rect.right - self.edge(), len);
    }

    // Scrolling moves the viewport. Only the pointer determines the hot row.
    pub fn pointer(self: *Popup, e: *const types.PointerEvent) bool {
        if (self.grab) |offset| {
            const range = self.rect.height() - self.thumb().height();
            if (range > 0) {
                const y = std.math.clamp(e.y - self.rect.top - offset, 0, range);
                self.first = @intCast(@divTrunc(y * (self.count - self.rows) + @divTrunc(range, 2), range));
            }
            if (e.kind == .up) self.grab = null;
        } else if (e.kind == .wheel) {
            const step = @min(3, self.rows);
            if (e.wheel_delta_y < 0) self.first = @min(self.first +| step, self.count - self.rows);
            if (e.wheel_delta_y > 0) self.first -|= step;
        } else if (e.kind == .down and e.button == .left and self.rect.contains(e.x, e.y) and e.x >= self.edge()) {
            const r = self.thumb();
            if (e.y < r.top) {
                self.first -|= self.rows;
            } else if (e.y >= r.bottom) {
                self.first = @min(self.first +| self.rows, self.count - self.rows);
            } else self.grab = e.y - r.top;
        } else if (e.kind != .move) return false;
        self.hover = if (self.grab == null) self.hit(e.x, e.y) else null;
        return true;
    }
};

pub fn tool_button(t: ToolKind) ToolbarButtonId {
    return @fromBackingInt(@intCast(@backingInt(t)));
}

fn button_icon(btn: ToolbarButtonId) icons.IconKind {
    if (button_to_tool(btn)) |tool| return @fromBackingInt(@intCast(@backingInt(tool) - 1));
    return switch (btn) {
        .action_undo => .undo,
        .action_redo => .redo,
        .action_long => .long_shot,
        .action_rec => .rec,
        .action_ocr => .ocr,
        .action_ocr_copy => .ocr_copy,
        .action_pin => .pin,
        .action_save => .save,
        .action_close => .close,
        .action_ok => .ok,
        else => unreachable,
    };
}

// Compute the property runs twice, once to measure and once to place. No separate
// table of widths can get out of sync with the hit regions.
pub const ToolbarLayout = struct {
    bar_rect: Rect = .{},
    prop_rect: Rect = .{},
    buttons: [18]ToolbarButtonId = @splat(.none),
    button_rects: [18]Rect = @splat(.{}),
    sep_rects: [6]Rect = @splat(.{}),
    sep_count: usize = 0,
    size_rects: [3]Rect = @splat(.{}),
    color_rects: [types.PALETTE_SIZE]Rect = @splat(.{}),
    slider: Rect = .{},
    action_rects: [9]Rect = @splat(.{}),
    action_ids: [9]PropActionId = @splat(.none),
    action_count: usize = 0,
    stroke: u8 = 0,
    button: i32 = 30,
    pad: i32 = 4,
    sep: i32 = 9,

    const Run = struct {
        bar: *ToolbarLayout,
        x: i32,
        y: i32,

        fn take(self: *Run, count: i32) Rect {
            const r = box(self.x, self.y, self.bar.button * count, self.bar.button);
            self.x = r.right;
            return r;
        }

        fn action(self: *Run, id: PropActionId, count: i32) void {
            const b = self.bar;
            b.action_ids[b.action_count] = id;
            b.action_rects[b.action_count] = self.take(count);
            b.action_count += 1;
        }

        fn separate(self: *Run) void {
            const b = self.bar;
            b.sep_rects[b.sep_count] = box(self.x + @divTrunc(b.sep, 2), self.y + @divTrunc(b.button, 5), 1, b.button - 2 * @divTrunc(b.button, 5));
            b.sep_count += 1;
            self.x += b.sep;
        }
    };

    fn property_row(self: *ToolbarLayout, state: PropBarState, x: i32, y: i32) i32 {
        var row = Run{ .bar = self, .x = x + self.pad, .y = y + self.pad };
        const tool = state.tool;
        if (tool == .text or tool == .number) {
            row.action(.select_font, 3);
            row.separate();
        }
        // Keep the controls in place even when the only layer cannot move.
        const order = state.has_picked;
        if (order) {
            row.action(.bring_front, 1);
            row.action(.send_back, 1);
            if (tool != .spot) row.separate();
        }
        if (tool == .spot or tool == .none) return if (order) row.x - x + self.pad else 0;
        if (tool == .lens) {
            self.slider = row.take(if (state.has_picked) 5 else 4);
            if (state.has_picked) {
                var a: [16]u8 = undefined;
                var b: [16]u8 = undefined;
                const chars = zoom_label(&a, state.size_value()).len + zoom_label(&b, state.zoom_limit).len;
                const extra = @max(0, @as(i32, @intCast(chars)) - 10) * @divTrunc(row.bar.button, 4);
                self.slider.right += extra;
                row.x += extra;
            }
        } else {
            for (&self.size_rects) |*r| r.* = row.take(1);
            self.slider = row.take(3);
            if (tool == .mosaic) {
                row.action(.random_mosaic, 1);
                return row.x - x + self.pad;
            }
            row.separate();
            if (state.variant_count() != 0) {
                row.action(.variants, 3);
                if (state.variant_count() == 3) {
                    row.action(.outline, 1);
                    row.action(.solid, 1);
                    row.action(.bordered, 1);
                }
                if (tool == .marker) row.action(.opacity, 1);
                row.separate();
            } else if (tool == .text or tool == .number) {
                if (tool == .text) {
                    row.action(.text_bold, 1);
                    row.action(.text_italic, 1);
                    row.action(.text_shadow, 1);
                    row.action(.text_outline, 1);
                } else row.action(.caption_tail, 1);
                row.action(.caption_frame, 1);
                row.separate();
            }
        }
        row.action(.custom_color, 1);
        return row.x - x + self.pad;
    }

    pub fn compute(sel: Rect, bounds: Rect, scale: f32, show_props: bool, state: PropBarState, position: ?types.Point) ToolbarLayout {
        var b = ToolbarLayout{ .stroke = state.groups.stroke };
        const gap = px(6, scale);
        // Exact visible-button count: regular = 8 tools + long/rec/ocr/close/ok
        // (+ocr); pin-edit drops long/rec but keeps undo/redo/pin/save and both
        // ocr entries. The fit loop sizes the surface from this, so an
        // underestimate would draw the last button past the bar surface.
        const count: i32 = 12 + 2 * @as(i32, @intFromBool(state.pin_edit)) +
            (1 + @as(i32, @intFromBool(state.pin_edit))) * @as(i32, @intFromBool(state.show_ocr));
        const split = count * px(30, scale) + 2 * (px(9, scale) + px(4, scale)) > bounds.width();
        var bs = @min(px(30, scale), 255);
        var tw: i32 = 0;
        var pw: i32 = 0;
        var th: i32 = 0;
        var ph: i32 = 0;
        while (true) : (bs -= 1) {
            b.button = bs;
            b.pad = @max(1, px(4, float(bs) / 30));
            b.sep = @max(1, px(9, float(bs) / 30));
            tw = 2 * b.pad + if (split) @max(8 * bs, (count - 8) * bs + b.sep) else count * bs + 2 * b.sep;
            pw = if (show_props) b.property_row(state, 0, 0) else 0;
            b.action_count = 0;
            b.sep_count = 0;
            th = bs + 2 * b.pad + if (split) bs else 0;
            ph = if (pw == 0) 0 else bs + 2 * b.pad;
            if (bs <= 2 or (@max(tw, pw) <= bounds.width() and th + ph + gap <= bounds.height())) break;
        }
        var x = std.math.clamp(sel.right - tw, bounds.left, @max(bounds.left, bounds.right - tw));
        const total = th + ph + if (ph == 0) @as(i32, 0) else gap;
        var y = sel.bottom + gap;
        var py = y + th + gap;
        if (y + total > bounds.bottom) {
            if (sel.top - gap - total >= bounds.top) {
                y = sel.top - gap - th;
            } else {
                y = std.math.clamp(sel.bottom - gap - th, @min(bounds.top + total - th, @max(bounds.top, bounds.bottom - th)), @max(bounds.top, bounds.bottom - th));
            }
            py = @max(bounds.top, y - gap - ph);
        }
        var left = @min(x, @max(bounds.left, bounds.right - pw));
        if (position) |pos| {
            const group = box(x, y, tw, th).unite(box(left, py, pw, ph));
            const dx = std.math.clamp(pos.x - x, bounds.left - group.left, @max(bounds.left - group.left, bounds.right - group.right));
            const dy = std.math.clamp(pos.y - y, bounds.top - group.top, @max(bounds.top - group.top, bounds.bottom - group.bottom));
            x += dx;
            left += dx;
            y += dy;
            py += dy;
        }
        b.bar_rect = box(x, y, tw, th);
        var row = Run{ .bar = &b, .x = x + b.pad, .y = y + b.pad };
        const order = [_]ToolbarButtonId{
            tool_button(state.groups.shape), if (b.stroke < 3) .tool_line else .tool_arrow, tool_button(state.groups.brush),
            .tool_mosaic,                    .tool_text,                                    .tool_number,
            .tool_spot,                      .tool_lens,                                    .action_undo,
            .action_redo,                    .action_long,                                  .action_rec,
            .action_ocr,                     .action_ocr_copy,                              .action_pin,
            .action_save,                    .action_close,                                 .action_ok,
        };
        var n: usize = 0;
        for (order, 0..) |id, i| {
            if (!Actions.visible(id, state.pin_edit, state.show_ocr)) continue;
            if (i == 8 and split) {
                row.x = x + b.pad;
                row.y += bs;
            } else if (i == 8 or n == 10) row.separate();
            b.buttons[n] = id;
            b.button_rects[n] = row.take(1);
            n += 1;
        }
        if (pw > 0) {
            b.prop_rect = box(left, py, pw, ph);
            _ = b.property_row(state, left, py);
        }
        return b;
    }

    // Prefer the outside of the two rows, reversing at monitor edges.
    pub fn popup(self: *const ToolbarLayout, bounds: Rect, sel: Rect, state: PropBarState, opacity: bool) Popup {
        const anchor = self.action_rect(if (opacity) .opacity else .variants);
        const count: u8 = if (opacity) 10 else state.variant_count();
        if (count == 0 or anchor.is_empty()) return .{};
        const selected: u8 = if (opacity) @intCast(@divTrunc(@as(u16, state.marker_alpha) * 10 + 127, 255) -| 1) else state.variant();
        return self.place_popup(bounds, sel, anchor.left, self.button * 3, .{ .count = count, .opacity = opacity, .selected = selected });
    }

    // Shift+F10 exposes the 1.x shortcuts without adding a permanent button.
    pub fn more(self: *const ToolbarLayout, bounds: Rect, sel: Rect, state: PropBarState, actions: Actions, cfg: *const config.Config, host: *const types.Platform) Popup {
        const ids = [_]ToolbarButtonId{
            .tool_ellipse, .tool_line,  .tool_marker,     .tool_number, .tool_spot,  .tool_lens,
            .action_redo,  .action_ocr, .action_ocr_copy, .action_long, .action_rec,
        };
        var menu = Popup{ .hover = 0 };
        var width = self.button * 6;
        const row = @divTrunc(self.button * 4, 5);
        for (ids) |id| {
            if (!Actions.visible(id, state.pin_edit, state.show_ocr) or !actions.enabled(id)) continue;
            menu.commands[menu.count] = id;
            menu.count += 1;
            width = @max(width, command_row(id, cfg, host, null, .{ .bottom = row }, 0));
        }
        return self.place_popup(bounds, sel, self.bar_rect.left, width, menu);
    }

    pub fn place_popup(self: *const ToolbarLayout, bounds: Rect, sel: Rect, left: i32, width: i32, options: Popup) Popup {
        const count = options.count;
        const bars = self.bar_rect.unite(self.prop_rect);
        const top = bars.top - bounds.top;
        const bottom = bounds.bottom - bars.bottom;
        const height = if (options.commands[0] == .none and options.families.len == 0) self.button else @divTrunc(self.button * 4, 5);
        const room = @max(1, top, bottom);
        const row = @max(1, @min(height, @divTrunc(room, @min(3, count))));
        // A long list can show fewer rows on the clear side of the bars.
        // Short lists prefer whichever side can show all choices.
        const min_rows = if (count > 12) @as(u16, 5) else count;
        const w = @min(width, bounds.width());
        const x = std.math.clamp(left, bounds.left, bounds.right - w);
        var above = self.prop_rect.top < self.bar_rect.top;
        if (@min(top, bottom) < min_rows * row) {
            above = top > bottom;
        } else {
            const h = @min(count, 12) * row;
            const a = box(x, bars.top - @min(h, top), w, @min(h, top)).intersect(sel).height();
            const b = box(x, bars.bottom, w, @min(h, bottom)).intersect(sel).height();
            if (a != b) above = a < b;
        }
        const space = if (above) top else bottom;
        const rows: u16 = @intCast(@min(count, 12, @max(1, @divTrunc(space, row))));
        const h = row * rows;
        const y = if (above) bars.top - h else bars.bottom;
        var menu = options;
        menu.rect = box(x, y, w, h);
        menu.row = row;
        menu.rows = rows;
        menu.first = @min(menu.selected -| (rows / 2), count - rows);
        return menu;
    }

    pub fn background(self: *const ToolbarLayout, x: i32, y: i32) bool {
        if (self.bar_rect.contains(x, y)) return self.hit_button(x, y) == .none;
        return self.prop_rect.contains(x, y) and !self.slider.contains(x, y) and self.hit_size(x, y) == null and
            self.hit_prop_action(x, y) == .none and self.hit_color(x, y) == null;
    }

    pub fn hit_button(self: *const ToolbarLayout, x: i32, y: i32) ToolbarButtonId {
        if (self.bar_rect.contains(x, y)) for (self.button_rects, self.buttons) |r, id| {
            if (r.contains(x, y)) return id;
        };
        return .none;
    }

    pub fn button_rect(self: *const ToolbarLayout, id: ToolbarButtonId) ?Rect {
        for (self.buttons, self.button_rects) |btn, r| if (btn == id and id != .none) return r;
        return null;
    }

    pub fn action_rect(self: *const ToolbarLayout, id: PropActionId) Rect {
        for (self.action_ids[0..self.action_count], 0..) |act, i| if (act == id) return self.action_rects[i];
        return .{};
    }

    pub fn hit_size(self: *const ToolbarLayout, x: i32, y: i32) ?u8 {
        for (self.size_rects, 0..) |r, i| if (r.contains(x, y)) return @intCast(i);
        return null;
    }

    pub fn hit_prop_action(self: *const ToolbarLayout, x: i32, y: i32) PropActionId {
        for (self.action_rects[0..self.action_count], 0..) |r, i| if (r.contains(x, y)) return self.action_ids[i];
        return .none;
    }

    pub fn hit_color(self: *const ToolbarLayout, x: i32, y: i32) ?u8 {
        for (self.color_rects, 0..) |r, i| if (r.contains(x, y)) return @intCast(i);
        return null;
    }

    pub fn hover_at(self: *const ToolbarLayout, x: i32, y: i32) Hover {
        if (self.prop_rect.contains(x, y)) {
            if (self.slider.contains(x, y)) return .{ .rect = self.slider, .item = .slider };
            if (self.hit_size(x, y)) |i| return .{ .rect = self.size_rects[i], .item = .{ .size = i } };
            if (self.hit_color(x, y)) |i| return .{ .rect = self.color_rects[i], .item = .{ .color = i } };
            const id = self.hit_prop_action(x, y);
            if (id != .none) return .{ .rect = self.action_rect(id), .item = .{ .action = id } };
        } else if (self.bar_rect.contains(x, y)) {
            const id = self.hit_button(x, y);
            if (self.button_rect(id)) |r| return .{ .rect = r, .item = .{ .button = id } };
        }
        return .{};
    }

    // A popup hint goes beside its row. All other hints stay outside both bars.
    pub fn tooltip_rect(self: *const ToolbarLayout, anchor: Rect, menu: Rect, bounds: Rect, w: i32, h: i32, gap: i32) Rect {
        if (w > bounds.width() or h > bounds.height()) return .{};
        const bars = self.bar_rect.unite(self.prop_rect);
        if (!menu.is_empty() and h <= menu.height()) {
            const y = std.math.clamp(@divTrunc(anchor.top + anchor.bottom - h, 2), menu.top, menu.bottom - h);
            if (menu.right + gap + w <= bounds.right) return box(menu.right + gap, y, w, h);
            if (menu.left - gap - w >= bounds.left) return box(menu.left - gap - w, y, w, h);
        }
        const area = bars.unite(menu);
        const x = std.math.clamp(@divTrunc(anchor.left + anchor.right - w, 2), bounds.left, bounds.right - w);
        const above = area.top - gap - h;
        const below = area.bottom + gap;
        const prefer_above = if (menu.is_empty()) self.prop_rect.top < self.bar_rect.top and !self.prop_rect.is_empty() else menu.top < bars.top;
        if (above >= bounds.top and (prefer_above or below + h > bounds.bottom)) return box(x, above, w, h);
        if (below + h <= bounds.bottom) return box(x, below, w, h);
        return .{};
    }
};

fn stroke_icon(s: *const draw.Surface, r: Rect, size: f32, choice: u8, ink: u32) void {
    const u = size / 20;
    const x = (float(r.left + r.right) - size) * 0.5;
    const y = (float(r.top + r.bottom) - size) * 0.5;
    const end: f32 = if (choice < 3) 17 else 12;
    const w = @max(1, u * 1.7);
    draw.patterned_line(s, x + 3 * u, y + 17 * u, x + end * u, y + (20 - end) * u, if (choice < 6 and choice >= 3) w * 0.55 else w, w, ink, 255, choice % 3);
    if (choice >= 3) draw.draw_convex_polygon(s, &.{ x + 17 * u, y + 3 * u, x + 9 * u, y + 5 * u, x + 15 * u, y + 11 * u }, ink, 255);
}

pub fn render_toolbar(pixels: []u32, b: *const ToolbarLayout, active: ToolKind, hovered: ToolbarButtonId, pressed: ToolbarButtonId, actions: Actions, pal: *const UiPalette) void {
    const s = surface(pixels, b.bar_rect, pal);
    const scale = float(b.button) / 30;
    for (b.sep_rects[0..b.sep_count]) |r| draw.fill_rect(&s, r, pal.sep);
    const button = ui_style.Button{ .inset = px(2, scale) };
    for (b.buttons, b.button_rects) |id, r| {
        if (id == .none) break;
        const disabled = !actions.enabled(id);
        const selected = button_to_tool(id) == active;
        if (!disabled) {
            _ = button.paint(&s, r, pal.button_bg(.{ .hovered = id == hovered, .pressed = id == pressed, .selected = selected }));
        }
        const ink = if (id == .action_ok) pal.ok_green else pal.button_ink(disabled, selected);
        const size = float(px(18, scale));
        if ((id == .tool_arrow or id == .tool_line) and b.stroke % 3 != 0) {
            stroke_icon(&s, r, size, b.stroke, ink);
        } else {
            icon(&s, r, size, if (id == .tool_arrow and b.stroke >= 6) .arrow_uniform else button_icon(id), ink);
        }
    }
}

fn variant_preview(s: *const draw.Surface, r: Rect, state: PropBarState, index: u8, ink: u32) void {
    const tool = state.variant_tool(index);
    const h = float(r.height());
    const pen = @max(1, h * 0.1);
    const x0 = float(r.left) + pen * 0.5;
    const x1 = float(r.right) - pen * 0.5;
    const y = float(r.top + r.bottom) * 0.5;
    switch (tool) {
        .line => draw.draw_styled_line(s, x0, y, x1, y, pen, ink, 255, index % 3),
        .arrow => draw.draw_arrow(s, x0, y, x1, y, pen, ink, 255, index >= 6, index % 3),
        else => icon(s, r, h * 0.64, button_icon(tool_button(tool)), ink),
    }
}

// Measure the translated labels and the actual bindings once on opening.
// Use the same two columns when painting, including custom shortcuts.
fn command_row(id: ToolbarButtonId, cfg: *const config.Config, host: *const types.Platform, surface_opt: ?*const draw.Surface, r: Rect, ink: u32) i32 {
    const measure = host.text_measure orelse return 0;
    const action = button_keys[@backingInt(id)];
    const locale = Locale{ .language = cfg.active_language() };
    const h = r.height();
    const font = types.Font{ .pixel_size = float(h) * 0.54 };
    var buf: [32]u8 = undefined;
    var width = h * 2;
    for ([_][]const u8{ locale.editor_name(action), cfg.editor_label(action, &buf) }, 0..) |text, i| {
        if (text.len == 0) continue;
        const sz = measure(host.context, &font, text.ptr, text.len);
        width += sz.width;
        if (surface_opt) |s| {
            const x = if (i == 0) r.left + h else r.right - @divTrunc(h, 3) - sz.width;
            annotation.render_styled_text(s, host, x, r.top + @divTrunc(h - sz.height, 2), &font, sz, text, ink, if (i == 0) 255 else 200, false, .{});
        }
    }
    return width;
}

// Fit the name with the same native metrics used to draw it. Keep the
// dropdown arrow clear, even on a scaled-down toolbar.
noinline fn family_label(s: *const draw.Surface, host: *const types.Platform, r: Rect, size: f32, name: []const u8, ink: u32) void {
    const measure = host.text_measure orelse return;
    const font = types.Font{ .pixel_size = size };
    var text = name;
    var sz = measure(host.context, &font, text.ptr, text.len);
    var buf: [128]u8 = undefined;
    if (sz.width > r.width()) {
        const dots = "…";
        var cuts: [buf.len]u8 = undefined;
        var n: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(name).iterator();
        var joined = false;
        while (it.i <= buf.len - dots.len) {
            const i = it.i;
            const c = it.nextCodepoint() orelse break;
            const keep = joined or c == 0x200d or (c >= 0x300 and c <= 0x36f) or
                (c >= 0xfe00 and c <= 0xfe0f) or (c >= 0x1f3fb and c <= 0x1f3ff);
            joined = c == 0x200d;
            if (keep or (i > 0 and name[i - 1] == ' ')) continue;
            cuts[n] = @intCast(i);
            n += 1;
        }
        var lo: usize = 0;
        while (lo < n) {
            const mid = lo + (n - lo) / 2;
            const end = cuts[mid];
            @memcpy(buf[0..end], name[0..end]);
            buf[end..][0..dots.len].* = dots.*;
            const fit = measure(host.context, &font, &buf, end + dots.len);
            if (fit.width <= r.width()) {
                sz = fit;
                lo = mid + 1;
            } else n = mid;
        }
        if (lo == 0) return;
        const end = cuts[lo - 1];
        @memcpy(buf[0..end], name[0..end]);
        buf[end..][0..dots.len].* = dots.*;
        text = buf[0 .. end + dots.len];
    }
    var line = s.*;
    line.clip = r;
    annotation.render_styled_text(&line, host, r.left, r.top + @divTrunc(r.height() - sz.height, 2), &font, sz, text, ink, 255, false, .{});
}

pub fn render_popup(pixels: []u32, menu: Popup, state: PropBarState, pal: *const UiPalette, platform: ?*const types.Platform, cfg: *const config.Config) void {
    const s = surface(pixels, menu.rect, pal);
    const row = ui_style.Button{};
    for (menu.first..menu.first + menu.rows) |idx| {
        const i: u16 = @intCast(idx);
        const r = menu.item(i);
        const id = if (menu.commands[0] == .none) ToolbarButtonId.none else menu.commands[i];
        const selected = if (id == .none) i == menu.selected else id == tool_button(state.tool);
        _ = row.paint(&s, r, pal.button_bg(.{ .hovered = menu.hover == i, .selected = selected }));
        if (id != .none) {
            const ink = pal.button_ink(false, selected);
            icon(&s, box(r.left, r.top, menu.row, menu.row), float(menu.row) * 0.65, button_icon(id), ink);
            _ = command_row(id, cfg, platform orelse continue, &s, r, ink);
        } else if (menu.families.len != 0) {
            const pad = @divTrunc(menu.row, 3);
            const label = box(r.left + pad, r.top, r.width() - 2 * pad, r.height());
            family_label(&s, platform orelse continue, label, float(menu.row) * 0.54, menu.families[i], pal.button_ink(false, selected));
        } else if (menu.opacity) {
            var buf: [8]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{d}%", .{(i + 1) * 10}) catch continue;
            annotation.render_native_text(&s, platform, @divTrunc(r.left + r.right, 2), @divTrunc(r.top + r.bottom, 2), float(menu.row) * 0.46, false, label, pal.ink, 255, true);
        } else {
            const pad = @divTrunc(r.height(), 4);
            variant_preview(&s, box(r.left + pad, r.top, r.width() - 2 * pad, r.height()), state, @intCast(i), pal.ink);
        }
    }
    if (menu.rows < menu.count) {
        const t = menu.thumb();
        const pad = @max(1, @divTrunc(t.width(), 4));
        draw.fill_rounded_rect(&s, box(t.left + pad, t.top + 2, t.width() - 2 * pad, t.height() - 4), float(pad), pal.ink, if (menu.grab != null) 175 else 105);
    }
    draw.draw_frame(&s, menu.rect, 1, pal.edge, 255);
}

pub fn slider_track(r: Rect, lens: bool) [2]i32 {
    const pad = @max(1, @divTrunc(r.height(), if (lens) @as(i32, 5) else 3));
    const x = r.left + pad;
    return .{ x, if (lens) x + @divTrunc(r.height() * 12, 5) else @max(x + 1, r.right - pad - 1) };
}

// Keep typography controls independent of the system font and text layout.
fn style_icon(s: *const draw.Surface, r: Rect, id: PropActionId, shape: ToolKind, ink: u32, bg: u32) void {
    const cx = float(r.left + r.right) * 0.5;
    const cy = float(r.top + r.bottom) * 0.5;
    const side = float(r.width()) * 0.56;
    const rect = r.inflate(-@as(i32, @max(3, @divTrunc(r.width(), 4))));
    const radius = float(rect.width()) * 0.5;
    const width = @max(1.3, side * 0.13);
    const x = cx - side * 0.5;
    const y = cy - side * 0.5;
    switch (id) {
        .outline, .solid, .bordered => {
            const border: i32 = @max(1, px(2, float(r.width()) / 30));
            switch (shape) {
                .star => draw.draw_star(s, rect, float(border), if (id == .bordered) bg else ink, ink, 255, @backingInt(id) - @backingInt(PropActionId.outline)),
                .ellipse => {
                    if (id == .outline) {
                        const rad = radius - float(border) * 0.5;
                        draw.draw_ellipse(s, cx, cy, rad, rad, float(border), ink, 255);
                    } else {
                        draw.fill_ellipse(s, cx, cy, radius, radius, ink, 255);
                        const rad = radius - 1.25 * float(border);
                        if (id == .bordered) draw.draw_ellipse(s, cx, cy, rad, rad, float(border) * 0.75, bg, 255);
                    }
                },
                else => {
                    if (id == .outline) draw.draw_frame(s, rect, border, ink, 255) else draw.fill_rect(s, rect, ink);
                    if (id == .bordered) draw.draw_frame(s, rect.inflate(-border), @max(1, @divTrunc(border, 2)), bg, 255);
                },
            }
        },
        .opacity => {
            draw.draw_disc(s, cx - radius * 0.34, cy, radius * 0.66, ink, 110);
            draw.draw_disc(s, cx + radius * 0.34, cy, radius * 0.66, ink, 210);
        },
        .text_bold => {
            const w = @max(1.5, side * 0.17);
            const l = x + side * 0.22;
            const t = y + side * 0.12;
            const m = y + side * 0.49;
            const b = y + side * 0.88;
            draw.draw_line(s, l, t, l, b, w, ink, 255);
            draw.draw_polyline(s, &.{ l, t, l + side * 0.35, t, l + side * 0.50, t + side * 0.08, l + side * 0.50, m - side * 0.08, l + side * 0.35, m, l, m }, w, ink, 255, false);
            draw.draw_polyline(s, &.{ l, m, l + side * 0.41, m, l + side * 0.56, m + side * 0.09, l + side * 0.56, b - side * 0.09, l + side * 0.41, b, l, b }, w, ink, 255, false);
        },
        .text_italic => {
            const t = y + side * 0.13;
            const b = y + side * 0.87;
            draw.draw_line(s, cx - side * 0.08, t, cx + side * 0.30, t, width, ink, 255);
            draw.draw_line(s, cx - side * 0.30, b, cx + side * 0.08, b, width, ink, 255);
            draw.draw_line(s, cx + side * 0.11, t, cx - side * 0.11, b, width, ink, 255);
        },
        .text_outline => {
            const a = [_]f32{ x + side * 0.12, y + side * 0.87, cx, y + side * 0.10, x + side * 0.88, y + side * 0.87 };
            for ([_]u32{ ink, bg }, 0..) |color, i| {
                const pen = if (i == 0) width * 2 else width * 0.83;
                draw.draw_polyline(s, &a, pen, color, 255, false);
                draw.draw_line(s, x + side * 0.24, y + side * 0.62, x + side * 0.76, y + side * 0.62, pen, color, 255);
            }
        },
        .caption_frame, .caption_tail => {
            const face = if (id == .caption_tail) rect else rect.inflate(1);
            draw.fill_rounded_rect(s, face, width, ink, 255);
            if (id == .caption_tail) {
                const edge = float(face.left);
                draw.draw_convex_polygon(s, &.{ edge, cy - width * 2, edge - width * 2, cy, edge, cy + width * 2 }, ink, 255);
            }
            const top = if (id == .caption_tail) cy else cy - radius * 0.5;
            draw.draw_line(s, cx - side * 0.25, top, cx + side * 0.25, top, width, bg, 255);
            if (id == .caption_frame) draw.draw_line(s, cx, top, cx, cy + radius * 0.5, width, bg, 255);
        },
        .text_shadow => {
            for ([_]u8{ 95, 255 }) |alpha| {
                const off = if (alpha == 255) 0 else @max(1.6, side * 0.14);
                const l = x + off;
                const t = y + off;
                draw.draw_polyline(s, &.{ l + side * 0.13, t + side * 0.83, l + side * 0.45, t + side * 0.11, l + side * 0.77, t + side * 0.83 }, width, ink, alpha, false);
                draw.draw_line(s, l + side * 0.24, t + side * 0.60, l + side * 0.66, t + side * 0.60, width, ink, alpha);
            }
        },
        else => {},
    }
}

fn zoom_label(buf: []u8, milli: i32) []const u8 {
    const n: u32 = @intCast(milli);
    const value = std.fmt.bufPrint(buf, "{d}.{d:0>3}", .{ n / 1000, n % 1000 }) catch return "";
    const len = std.mem.trimEnd(u8, std.mem.trimEnd(u8, value, "0"), ".").len;
    if (len + "×".len > buf.len) return "";
    @memcpy(buf[len..][0.."×".len], "×");
    return buf[0 .. len + "×".len];
}

fn zoom_caption(buf: []u8, state: PropBarState) []const u8 {
    if (!state.has_picked) return zoom_label(buf, state.size_value());
    var current: [16]u8 = undefined;
    var limit: [16]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} / {s}", .{ zoom_label(&current, state.size_value()), zoom_label(&limit, state.size_range()[1]) }) catch "";
}

pub fn render_propbar(pixels: []u32, b: *const ToolbarLayout, state: PropBarState, cfg: *const config.Config, pal: *const UiPalette, platform: ?*const types.Platform, hover: Rect) void {
    const s = surface(pixels, b.prop_rect, pal);
    const palette = &cfg.palette;
    const scale = float(b.button) / 30;
    const size = float(px(18, scale));
    const inset = px(2, scale);
    const button = ui_style.Button{ .inset = inset };
    for (b.sep_rects[0..b.sep_count]) |r| draw.fill_rect(&s, r, pal.sep);
    const color = if (state.has_picked) state.picked_color else if (state.color_index >= types.PALETTE_SIZE) state.custom_color else palette[state.color_index];
    const ink = if (state.tool == .mosaic or color == pal.preview_fallback_rgb) pal.ink else color;
    const radii = [_]f32{ 2.2, 3.6, 5.4 };
    for (b.size_rects, 0..) |r, i| {
        if (r.is_empty()) break;
        const selected = i == state.size_index and state.custom_size == 0;
        _ = button.paint(&s, r, pal.button_bg(.{ .hovered = r.equals(hover), .selected = selected }));
        draw.draw_disc(&s, float(r.left + r.right) * 0.5, float(r.top + r.bottom) * 0.5, radii[i] * scale, ink, 255);
    }
    if (!b.slider.is_empty()) {
        const r = b.slider;
        const lens = state.tool == .lens;
        const track = slider_track(r, lens);
        const y = float(r.top + r.bottom) * 0.5;
        const range = state.size_range();
        const n = std.math.clamp(state.size_value(), range[0], range[1]);
        const x = float(track[0]) + float(track[1] - track[0]) * float(n - range[0]) / float(@max(1, range[1] - range[0]));
        const enabled = state.slider_enabled();
        draw.draw_line(&s, float(track[0]), y, float(track[1]), y, 2 * scale, pal.edge, 255);
        if (enabled) draw.draw_line(&s, float(track[0]), y, x, y, 2 * scale, pal.ink, 255);
        draw.draw_disc(&s, if (enabled) x else float(track[0]), y, 5 * scale, if (enabled) pal.ink else pal.disabled_ink, 255);
        if (lens) {
            var buf: [40]u8 = undefined;
            const label = zoom_caption(&buf, state);
            annotation.render_native_text(&s, platform, @divTrunc(track[1] + r.right, 2), @intFromFloat(y), 12 * scale, false, label, pal.ink, 255, true);
        }
    }
    for (0..b.action_count) |i| {
        const r = b.action_rects[i];
        const id = b.action_ids[i];
        const selected = switch (id) {
            .outline => state.fill_style == .outline,
            .solid => state.fill_style == .solid,
            .bordered => state.fill_style == .bordered,
            .text_bold => state.text_style & annotation.TEXT_BOLD != 0,
            .text_italic => state.text_style & annotation.TEXT_ITALIC != 0,
            .text_shadow => state.text_style & annotation.TEXT_SHADOW != 0,
            .text_outline => state.text_style & annotation.TEXT_OUTLINE != 0,
            .caption_frame => state.caption_frame,
            .caption_tail => state.caption_frame and state.caption_tail,
            .random_mosaic => state.random_mosaic,
            .custom_color => state.color_index >= types.PALETTE_SIZE,
            else => false,
        };
        const disabled = state.disabled(id);
        // A disabled property can still show its selected background.
        _ = button.paint(&s, r, pal.button_bg(.{ .hovered = !disabled and r.equals(hover), .selected = selected }));
        const fg = pal.button_ink(disabled, selected);
        if (id == .custom_color) {
            const swatch = r.inflate(-px(7, scale));
            draw.fill_rect(&s, swatch, state.custom_color);
            draw.draw_frame(&s, swatch, 1, pal.swatch_edge, 255);
            return;
        }
        const glyph: ?icons.IconKind = switch (id) {
            .bring_front => .front,
            .send_back => .back,
            .random_mosaic => .random_mosaic,
            else => null,
        };
        if (glyph) |ic| icon(&s, r, size, ic, fg) else switch (id) {
            .variants, .select_font => {
                const h = float(r.height());
                const x = float(r.right) - h * 0.32;
                const y = float(r.top + r.bottom) * 0.5;
                const a = h * 0.094;
                if (id == .select_font) {
                    const label = box(r.left + px(0.17, h), r.top, r.width() - px(0.73, h), r.height());
                    if (platform) |host| family_label(&s, host, label, h * 0.4, state.font_name(cfg), fg);
                } else variant_preview(&s, box(r.left + px(0.23, h), r.top, r.width() - px(0.76, h), r.height()), state, state.variant(), fg);
                draw.draw_polyline(&s, &.{ x - a, y - a * 0.5, x, y + a * 0.5, x + a, y - a * 0.5 }, @max(1, a * 0.48), fg, 255, false);
            },
            else => style_icon(&s, r, id, state.tool, fg, pal.bg),
        }
    }
    for (b.color_rects, 0..) |r, i| {
        if (r.is_empty()) break;
        _ = button.paint(&s, r, pal.button_bg(.{ .hovered = r.equals(hover) }));
        if (i == state.color_index) draw.draw_frame(&s, r.inflate(-px(3, scale)), @max(1, inset), pal.accent_ink, 255);
        const swatch = r.inflate(-px(7, scale));
        draw.fill_rect(&s, swatch, palette[i]);
        draw.draw_frame(&s, swatch, 1, pal.swatch_edge, 255);
    }
}

// Render the hover tooltip box matching original sniplite.
pub fn render_tooltip(
    pixels_buf: []u32,
    box_w: i32,
    box_h: i32,
    label: []const u8,
    font: *const types.Font,
    measured: types.Size,
    pal: *const UiPalette,
    platform: ?*const types.Platform,
) void {
    if (box_w <= 0 or box_h <= 0 or label.len == 0) return;

    const full = Rect{ .left = 0, .top = 0, .right = box_w, .bottom = box_h };
    const surf = draw.Surface{ .pixels = pixels_buf.ptr, .stride = box_w, .clip = full };

    draw.fill_rect(&surf, full, pal.tip_bg);
    draw.draw_frame(&surf, full, 1, pal.tip_edge, 255);
    annotation.render_styled_text(
        &surf,
        platform,
        @divTrunc(box_w, 2),
        @divTrunc(box_h, 2),
        font,
        measured,
        label,
        pal.tip_ink,
        255,
        true,
        .{},
    );
}

pub const PickerInfo = struct {
    copied: []const u8,
    lang: u32,
};

pub fn color_label(buf: []u8, rgb: u32, hex: bool) []const u8 {
    if (hex) {
        buf[0] = '#';
        buf[1..7].* = pixel.hex_rgb(rgb);
        return buf[0..7];
    }
    return std.fmt.bufPrint(buf, "{d}, {d}, {d}", .{ rgb >> 16 & 255, rgb >> 8 & 255, rgb & 255 }) catch unreachable;
}

// The picker shares the magnifier grid and adds both color codes and copy feedback.
pub fn render_magnifier(
    pixels_buf: []u32,
    box_w: i32,
    box_h: i32,
    source: *const types.Display,
    sample_point: types.Point,
    display_point: types.Point,
    scale: f32,
    show_hex: bool,
    picker: ?PickerInfo,
    platform: ?*const types.Platform,
) void {
    if (box_w <= 0 or box_h <= 0) return;
    const screen_pixels = source.pixels_bgra orelse return;
    const screen_stride: usize = @intCast(source.stride_pixels);

    @memset(pixels_buf[0..@intCast(box_w * box_h)], 0);
    const full_rect = Rect{ .left = 0, .top = 0, .right = box_w, .bottom = box_h };
    const surf = draw.Surface{ .pixels = pixels_buf.ptr, .stride = box_w, .clip = full_rect };

    const footer_h: i32 = @intFromFloat(@round((if (picker != null) @as(f32, 64) else 46) * scale));
    const grid_h = @max(box_h - footer_h - 2, 19);
    const cells_x: i32 = 25;
    const cells_y: i32 = 19;
    const cell_w = @max(@divTrunc(box_w - 2, cells_x), 3);
    const cell_h = @max(@divTrunc(grid_h, cells_y), 3);
    const half_x = @divTrunc(cells_x, 2);
    const half_y = @divTrunc(cells_y, 2);

    var cy: i32 = 0;
    while (cy < cells_y) : (cy += 1) {
        const sy = @max(0, @min(sample_point.y + (cy - half_y), source.pixel_height - 1));
        const src_row = screen_pixels + @as(usize, @intCast(sy)) * screen_stride;
        const py0 = 1 + cy * cell_h;
        if (py0 >= grid_h) break;

        var cx: i32 = 0;
        while (cx < cells_x) : (cx += 1) {
            const sx = @max(0, @min(sample_point.x + (cx - half_x), source.pixel_width - 1));
            const sample = src_row[@intCast(sx)] | 0xFF000000;
            const px0 = 1 + cx * cell_w;
            const span = @min(cell_w, box_w - px0);
            if (span <= 0) break;
            pixel.fill_solid_span(surf.pixel_ptr(px0, py0), @intCast(span), sample);
        }

        const first_row = surf.pixel_ptr(0, py0);
        const row_len: usize = @intCast(box_w);
        var ry: i32 = 1;
        while (ry < cell_h and py0 + ry <= grid_h) : (ry += 1) {
            @memcpy(surf.pixel_ptr(0, py0 + ry)[0..row_len], first_row[0..row_len]);
        }
    }

    const cx_left = 1 + half_x * cell_w;
    const cx_right = cx_left + cell_w;
    const cy_top = 1 + half_y * cell_h;
    const cy_bot = cy_top + cell_h;

    draw.fill_rect_alpha(&surf, .{ .left = 0, .top = cy_top, .right = cx_left, .bottom = cy_bot }, ui_style.selection_rgb, 110);
    draw.fill_rect_alpha(&surf, .{ .left = cx_right, .top = cy_top, .right = box_w, .bottom = cy_bot }, ui_style.selection_rgb, 110);
    draw.fill_rect_alpha(&surf, .{ .left = cx_left, .top = 0, .right = cx_right, .bottom = cy_top }, ui_style.selection_rgb, 110);
    draw.fill_rect_alpha(&surf, .{ .left = cx_left, .top = cy_bot, .right = cx_right, .bottom = grid_h }, ui_style.selection_rgb, 110);
    draw.draw_frame(&surf, .{ .left = cx_left, .top = cy_top, .right = cx_right, .bottom = cy_bot }, 1, 0xFFFFFF, 255);

    const footer_rect = Rect{ .left = 0, .top = grid_h + 1, .right = box_w, .bottom = box_h };
    draw.fill_rect(&surf, footer_rect, 0x1E1E1E);

    const center_px = screen_pixels[@as(usize, @intCast(sample_point.y)) * screen_stride + @as(usize, @intCast(sample_point.x))];
    const sample_rgb = center_px & 0xffffff;

    const pad_x: i32 = @intFromFloat(@round(8.0 * scale));
    const line1_y = grid_h + @as(i32, @intFromFloat(@round(4.0 * scale)));
    const line2_y = grid_h + @as(i32, @intFromFloat(@round(22.0 * scale)));

    var pos_buf: [32]u8 = undefined;
    const pos_str = if (picker != null)
        color_label(&pos_buf, sample_rgb, true)
    else
        std.fmt.bufPrint(&pos_buf, "{d}, {d}", .{ display_point.x, display_point.y }) catch "";
    annotation.render_native_text(&surf, platform, pad_x, line1_y, 12.0 * scale, false, pos_str, if (picker != null and show_hex) 0x87C8FF else 0xEAEAEA, 255, false);

    const sw_sz: i32 = @intFromFloat(@round(11.0 * scale));
    const sw_box = Rect{ .left = pad_x, .top = line2_y + 2, .right = pad_x + sw_sz, .bottom = line2_y + 2 + sw_sz };
    draw.fill_rect(&surf, sw_box, sample_rgb);
    draw.draw_frame(&surf, sw_box, 1, 0xFFFFFF, 220);

    var col_buf: [32]u8 = undefined;
    const prefix = if (picker != null) "RGB  " else "";
    @memcpy(col_buf[0..prefix.len], prefix);
    const value = color_label(col_buf[prefix.len..], sample_rgb, picker == null and show_hex);
    const col_str = col_buf[0 .. prefix.len + value.len];
    annotation.render_native_text(&surf, platform, sw_box.right + @as(i32, @intFromFloat(@round(6.0 * scale))), line2_y, 12.0 * scale, false, col_str, if (picker != null and !show_hex) 0x87C8FF else 0xEAEAEA, 255, false);
    if (picker) |info| {
        var msg: [64]u8 = undefined;
        const l = Locale.from_id(info.lang);
        const copied = l.tr(.copied);
        const hint = if (info.copied.len != 0)
            std.fmt.bufPrint(&msg, "{s}  {s}", .{ copied, info.copied }) catch ""
        else
            l.tr(.click_to_copy_esc_to);
        annotation.render_native_text(&surf, platform, pad_x, grid_h + px(40, scale), 11.0 * scale, false, hint, 0xDDDDDD, 255, false);
    }

    draw.draw_frame(&surf, full_rect, 1, 0x101010, 255);
}

fn badge_text(buf: *[52]u8, sel_w: i32, sel_h: i32, angle: ?i32) []const u8 {
    const dims = std.fmt.bufPrint(buf, "{d} × {d}", .{ sel_w, sel_h }) catch return "";
    var length = dims.len;
    if (angle) |t| {
        const a = @abs(t);
        const sign: []const u8 = if (t < 0) "-" else "";
        const suffix = if (a % 10 == 0) std.fmt.bufPrint(buf[length..], "  {s}{d}°", .{ sign, a / 10 }) catch return "" else std.fmt.bufPrint(buf[length..], "  {s}{d}.{d}°", .{ sign, a / 10, a % 10 }) catch return "";
        length += suffix.len;
    }
    return buf[0..length];
}

pub fn badge_width(platform: *const types.Platform, sel_w: i32, sel_h: i32, angle: ?i32, scale: f32) i32 {
    var buf: [52]u8 = undefined;
    const text = badge_text(&buf, sel_w, sel_h, angle);
    const font = types.Font{ .pixel_size = 12 * scale };
    const padding: i32 = @intFromFloat(@round(6 * scale));
    if (platform.text_measure) |measure| {
        const size = measure(platform.context, &font, text.ptr, text.len);
        if (size.width > 0) return size.width + 2 * padding;
    }
    return padding * (@as(i32, @intCast(text.len)) + 2);
}

// Render the badge in local coordinates before applying a tilted selection.
pub fn render_size_badge(pixels_buf: []u32, box_w: i32, box_h: i32, sel_w: i32, sel_h: i32, angle: ?i32, scale: f32, platform: ?*const types.Platform) void {
    if (box_w <= 0 or box_h <= 0) return;
    @memset(pixels_buf[0..@intCast(box_w * box_h)], 0);
    const full = Rect{ .left = 0, .top = 0, .right = box_w, .bottom = box_h };
    const surf = draw.Surface{ .pixels = pixels_buf.ptr, .stride = box_w, .clip = full };
    draw.fill_rect_alpha(&surf, full, 0x101010, 225);
    var buf: [52]u8 = undefined;
    const text = badge_text(&buf, sel_w, sel_h, angle);
    annotation.render_native_text(&surf, platform, @divTrunc(box_w, 2), @divTrunc(box_h, 2), 12 * scale, false, text, 0xffffff, 255, true);
}

// Map toolbar button IDs to annotation ToolKind.
pub fn button_to_tool(id: ToolbarButtonId) ?ToolKind {
    return switch (id) {
        .tool_rect => .rect,
        .tool_ellipse => .ellipse,
        .tool_line => .line,
        .tool_arrow => .arrow,
        .tool_pen => .pen,
        .tool_marker => .marker,
        .tool_mosaic => .mosaic,
        .tool_text => .text,
        .tool_number => .number,
        .tool_spot => .spot,
        .tool_lens => .lens,
        .tool_star => .star,
        else => null,
    };
}

// A long capture uses the same controls as the selection bar. Freeze its
// dimensions after the native host allocates the backing buffer.
pub const LongBar = extern struct {
    scale: f32,
    width: i32,
    height: i32,
    hover: i32,
    down: i32,
    automatic: i32,
    rows: i32,
    position: i32,
    lost: bool,
    full: bool,
    paint_revision: u8 = 0,
    partial: bool = false,

    const Control = enum(i32) { copy = 1, save, pin, ocr, text, edit, cancel, auto };
    // Keep the confirm button at the right edge, matching the selection bar.
    const controls = [_]struct { Control, icons.IconKind, @import("i18n.zig").StringId }{
        .{ .save, .save, .save },
        .{ .pin, .pin, .page_pin },
        .{ .edit, .pen, .edit_image },
        .{ .ocr, .ocr, .recognize_text },
        .{ .text, .ocr_copy, .copy_text },
        .{ .cancel, .close, .ui_cancel },
        .{ .copy, .ok, .copy },
    };

    fn caption(b: *const LongBar, width: i32, height: i32, lang: u32, buf: []u8) []const u8 {
        const l = Locale.from_id(lang);
        if (b.partial and b.hover != @backingInt(Control.cancel)) return l.tr(.wait_for_page);
        for (controls) |button| if (b.hover == @backingInt(button[0])) return l.tr(button[2]);
        if (b.lost) return l.tr(.scroll_back_to_reconnect);
        if (b.full) return l.tr(.size_limit_reached);
        if (b.hover == @backingInt(Control.auto)) return l.tr(if (b.automatic == 2) .pause_auto_scroll else .start_auto_scroll);
        if (b.automatic == 2) return l.tr(.scrolling_automatically);
        if (b.automatic == 3) return l.tr(.scroll_manually);
        if (b.rows == height) return l.tr(.scroll_to_capture);
        return std.fmt.bufPrint(buf, "{d} × {d}", .{ width, b.rows }) catch "";
    }

    pub fn layout(b: *LongBar, x: i32, y: i32, pixels: ?[*]u32, platform: *const types.Platform, dark: bool, lang: u32, ocr: bool, width: i32, height: i32) i32 {
        const scale = b.scale;
        const side = px(30, scale);
        const pad = px(4, scale);
        const left = pad + px(240, scale);
        if (b.width == 0) {
            b.width = left + side * (if (ocr) @as(i32, controls.len) else @as(i32, controls.len - 2)) + pad;
            b.height = side + pad * 2;
        }
        const status = box(pad, pad, left - pad, side);
        const pal = UiPalette.from_theme(dark);
        const surf = if (pixels) |out| surface(out[0..@intCast(b.width * b.height)], box(0, 0, b.width, b.height), pal) else null;
        const automatic = b.automatic != 0 and !b.lost and !b.full;
        if (automatic and status.contains(x, y)) return @backingInt(Control.auto);
        const face = ui_style.Button{ .inset = if (surf != null) px(2, scale) else 0 };
        var next = left;
        for (controls) |button| {
            const glyph = button[1];
            if ((glyph == .ocr or glyph == .ocr_copy) and left + side * @as(i32, controls.len) + pad > b.width) continue;
            const id = @backingInt(button[0]);
            const r = box(next, pad, side, side);
            next += side;
            if (r.contains(x, y)) return id;
            if (surf) |s| {
                // Copy is highlighted by default, but hover replaces that highlight.
                const hot = id == b.hover;
                _ = face.paint(&s, r, pal.button_bg(.{ .hovered = hot, .pressed = id == b.down, .selected = glyph == .ok and !hot }));
                icon(&s, r, 20 * scale, glyph, if (glyph == .ok) pal.ok_green else pal.ink);
            }
        }
        if (surf) |s| {
            if (automatic and b.hover == @backingInt(Control.auto)) {
                _ = face.paint(&s, status, pal.button_bg(.{ .hovered = true, .pressed = b.down == b.hover }));
            }
            var buf: [48]u8 = undefined;
            const label = b.caption(width, height, lang, &buf);
            // Never paint a long translation over the copy button.
            var caption_surface = s;
            caption_surface.clip.right = status.right - pad;
            annotation.render_native_text(&caption_surface, platform, px(10, scale), @divTrunc(b.height - px(16, scale), 2), 12 * scale, false, label, if (b.lost) 0xda6044 else pal.ink, 255, false);
        }
        return 0;
    }
};

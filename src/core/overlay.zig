//
// overlay.zig
//
// Multi-display interactive capture overlay state machine matching original sniplite:
// smart snap, 8-handle resize, 12 annotation tools, Shift constraints, endpoint grab,
// historical restyling, eyedropper sampling, full undo/redo, and zero-upload layers.
//

const std = @import("std");
const types = @import("types.zig");
const draw = @import("draw.zig");
const Damage = @import("damage.zig").Damage;
const annotation = @import("annotation.zig");
const TextCursor = @import("text_edit.zig").Cursor;
const toolbar = @import("toolbar.zig");
const ui_style = @import("ui_style.zig");
const events = @import("events.zig");
const capture_image = @import("capture_image.zig");
const hdr_png = @import("hdr_png.zig");
const config = @import("config.zig");

const rotation_ui = @import("rotation.zig");
const Rotation = rotation_ui.Rotation;
const Point = types.Point;
const Rect = types.Rect;
const ToolKind = annotation.ToolKind;

const DIM_PREMUL_BGRA: u32 = 0x70000000;

const Phase = enum {
    idle,
    choosing,
    dragging_select,
    editing,
    moving_select,
    resizing_select,
    drawing_anno,
    moving_anno,
    grabbing_endpoint,
};

const ResizeHandle = enum(u8) {
    none = 0,
    top_left,
    top,
    top_right,
    right,
    bottom_right,
    bottom,
    bottom_left,
    left,
};

// A consumer borrows the pixels until return. A rejected copy keeps the selection.
// Only copy supplies pixels. Other actions report how the user finished.
pub const CaptureSink = *const fn (ctx: ?*anyopaque, display: i32, box: Rect, bgra: ?[*]const u32, png: ?[*]const u8, len: usize, action: types.CaptureAction, scrolling: bool) callconv(.c) bool;

// Finished screenshots pin in reverse order (newest first), up to ten.
const History = struct {
    pixels: [10]?[]u32 = @splat(null),
    width: [10]i32 = @splat(0),
    height: [10]i32 = @splat(0),
    count: u32 = 0,
    cursor: u32 = 0, // Pins already made from the history; the next pin takes count - 1 - cursor.
};

const CaptureReply = struct {
    sink: CaptureSink,
    ctx: ?*anyopaque,
    display: i32,
    region: Rect,

    fn copy(self: CaptureReply, pixels: []const u32, width: i32, height: i32) bool {
        var box = self.region;
        box.right = box.left + width;
        box.bottom = box.top + height;
        return self.sink(self.ctx, self.display, box, pixels.ptr, null, 0, .copy, true);
    }
};

// Complete state for an active multi-display screenshot session.
pub const OverlaySession = struct {
    allocator: std.mem.Allocator,
    platform: *const types.Platform,
    cfg: *config.Config,

    // Process-only bindings never enter the preferences document.
    temporary: config.TemporaryKeys = @splat(@splat(0)),

    stream: events.Stream = .{},
    phase: Phase = .idle,
    color_pick_only: bool = false,
    picker_click: enum { idle, held, released } = .idle,
    picker_tile: [25 * 19]u32 = @splat(0),
    picker_ready: bool = false,
    picker_copied: [24]u8 = undefined,
    picker_length: usize = 0,
    picker_until: f64 = 0,
    // Only completed module installations are exposed to the editor.
    modules: struct { ocr: bool = false } = .{},
    ocr_after_select: bool = false,
    ocr_copy_directly: bool = false,
    ocr_open: bool = false,
    ocr_busy: bool = false,
    ocr_copy_pending: bool = false,
    ocr_session: u64 = 0,
    ocr_revision: u64 = 0,
    sampling_color: bool = false,
    pending_action: enum { none, save, copy, record, gif, long } = .none,

    displays: types.DisplayList = .{},
    active_display: i32 = 0,

    snap_rects: [types.MAX_SNAP_RECTS]Rect = @splat(.{}),
    snap_count: usize = 0,
    snap_index: usize = 0,
    snap_manual: bool = false,
    snap_point: Point = .{},
    pin_edit: bool = false,
    pin_offset: Point = .{},
    pin_before_drag: Point = .{},
    stitch_canvas: []u32 = &.{},
    history: History = .{},
    suppress_first_frame: bool = false,
    requested_selection: ?Rect = null,
    capture_target: union(enum) { none, desktop, region: Rect } = .none,
    sink: ?CaptureSink = null,
    sink_ctx: ?*anyopaque = null,
    // A scrolling screenshot outlives its overlay. Keep the original
    // selection and waiter separate from unrelated editor sessions.
    scroll_reply: ?CaptureReply = null,
    recognition: ?struct {
        reply: ?CaptureReply,
        scrolling: bool,
        copy: bool,
    } = null,
    size_editor: ?toolbar.SizeEditor = null,
    badge_rect: Rect = .{},
    magnifier_rect: Rect = .{},
    bar_position: ?Point = null,
    bar_grab: ?struct { offset: Point, before: ?Point, moved: bool = false } = null,
    rotation: Rotation = .{},
    resize_fraction: [2]f32 = .{ 0, 0 },

    cursor: Point = .{},
    drag_anchor: Point = .{},
    selection: Rect = .{},
    selection_before_drag: Rect = .{},
    active_handle: ResizeHandle = .none,

    active_tool: ToolKind = .none,
    groups: toolbar.Groups = .{},
    custom_sizes: [13]i32 = @splat(0),
    stroke_color: u32 = 0,
    popup: toolbar.Popup = .{},
    sliding: bool = false,
    pressed: toolbar.ToolbarButtonId = .none,
    revision: u64 = 1,
    handle_size: i32 = 0,
    handle_display: i32 = 0,
    handle_angle: f32 = 0,
    recent_brush: ?usize = null,
    original_cursor: Point = .{},
    resize_anno: ResizeHandle = .none,
    canvas_area: Rect = .{},
    canvas_bounds: Rect = .{},
    damage: ?Damage = null,
    size_index: u8 = 1,
    color_index: u8 = 0,
    custom_color: u32 = annotation.DEFAULT_PALETTE[0],
    fill_style: annotation.FillStyle = .outline,
    line_style: annotation.LineStyle = .solid,
    marker_alpha: u8 = 230,
    random_mosaic: bool = false,
    mosaic_seed_counter: u32 = 1,
    text_style: u8 = annotation.TEXT_SHADOW,
    lens_zoom_milli: i32 = 3000,

    hover: toolbar.Hover = .{},
    key_focus: bool = false,
    tooltip_visible: bool = false,
    picked_anno: ?usize = null,
    typing_text: bool = false,
    ime_active: bool = false,
    text_cursor: TextCursor = .{},
    caption_frame: bool = true,
    caption_tail: bool = true,
    text_background: bool = true,
    alt_held: bool = false,
    alt_drag: bool = false,
    dragging_caption: bool = false,
    number_editor: ?struct { original: u32, replace: bool = true } = null,

    // Snapshots borrow the face name for the lifetime of this capture.
    families: std.ArrayList([:0]const u8) = .empty,
    family: ?[*:0]const u8 = null,
    grab_part: annotation.GrabPart = .body,
    edit_snapshot: ?annotation.Annotation = null,
    live_anno: ?annotation.Annotation = null,
    annotations: annotation.AnnotationList = .{},
    tb_layout: toolbar.ToolbarLayout = .{},

    canvas_buf: []u32 = &.{},
    toolbar_buf: []u32 = &.{},
    propbar_buf: []u32 = &.{},
    handles_buf: []u32 = &.{},
    tooltip_buf: []u32 = &.{},
    magnifier_buf: []u32 = &.{},
    badge_buf: []u32 = &.{},
    show_hex: bool = false,

    dirty_layers: bool = false,
    dirty_canvas: bool = false,
    dirty_toolbar: bool = false,
    hover_main: bool = false,
    hover_prop: bool = false,
    dirty_popup: bool = false,
    dirty_tooltip: bool = false,
    dirty_magnifier: bool = false,
    dirty_badge: bool = false,
    last_badge_w: i32 = -1,
    badge_width: i32 = 0,
    last_badge_h: i32 = -1,

    // Initialize an idle overlay controller bound to platform and config.
    pub fn init(allocator: std.mem.Allocator, platform: *const types.Platform, cfg: *config.Config) OverlaySession {
        return .{
            .allocator = allocator,
            .platform = platform,
            .cfg = cfg,
        };
    }

    fn clear_families(self: *OverlaySession) void {
        self.family = null;
        for (self.families.items) |name| self.allocator.free(name);
        self.families.deinit(self.allocator);
        self.families = .empty;
    }

    // Free all retained scratch buffers and annotation history.
    pub fn deinit(self: *OverlaySession) void {
        self.set_hover(.{}, false);
        self.dismiss_ocr(true);
        self.clear_live_anno();
        self.clear_edit_snapshot();
        self.annotations.deinit(self.allocator);
        self.clear_families();
        self.release_surfaces();
        for (self.history.pixels) |pixels| if (pixels) |held| self.allocator.free(held);
    }

    // A host may present the last frame until the new one is uploaded.
    // Return the old storage for release after rendering, including on resize.
    noinline fn prepare_surface(self: *OverlaySession, buf: *[]u32, size: usize) ?[]u32 {
        if (buf.len >= size) return &.{};
        const old = buf.*;
        buf.* = self.allocator.alloc(u32, size) catch return null;
        return old;
    }

    // Scratch layers are copied on upload and fully redrawn on reuse.
    noinline fn prepare_scratch(self: *OverlaySession, buf: *[]u32, size: usize) bool {
        if (buf.len < size) {
            const old = self.prepare_surface(buf, size) orelse return false;
            self.allocator.free(old);
        }
        return true;
    }

    fn release_surfaces(self: *OverlaySession) void {
        @import("stitch_pages.zig").release(self.stitch_canvas);
        self.stitch_canvas = &.{};
        for ([_]*[]u32{ &self.canvas_buf, &self.toolbar_buf, &self.propbar_buf, &self.handles_buf, &self.tooltip_buf, &self.magnifier_buf, &self.badge_buf }) |buffer| {
            self.allocator.free(buffer.*);
            buffer.* = &.{};
        }
    }

    // Return true when an interactive capture overlay is open.
    pub fn is_active(self: *const OverlaySession) bool {
        return self.phase != .idle;
    }

    // Native text composition and selection stay in the editing phase.
    // A delayed command must not commit or dismiss either interaction.
    pub fn settled(self: *const OverlaySession, session: u64) bool {
        return self.ready(session) and !self.is_editing_text() and !self.text_cursor.dragging;
    }

    fn ready(self: *const OverlaySession, session: u64) bool {
        return self.phase == .editing and session == self.stream.session and self.number_editor == null and self.size_editor == null and self.bar_grab == null and !self.sliding and self.popup.count == 0 and self.pressed == .none and !self.sampling_color;
    }

    fn emit(self: *OverlaySession, kind: events.Kind, detail: u32) void {
        self.emit_input(kind, detail, 0, 0);
    }

    fn emit_input(self: *OverlaySession, kind: events.Kind, detail: u32, modifiers: u32, wheel: f32) void {
        if (self.stream.mask & @backingInt(kind) == 0) return;
        self.stream.push(.{
            .kind = kind,
            .detail = detail,
            .display = self.active_display,
            .point = self.cursor,
            .selection = self.selection,
            .tool = @backingInt(self.active_tool),
            .angle = self.rotation.radians,
            .modifiers = modifiers,
            .wheel = wheel,
        });
    }

    pub fn has_ocr(self: *const OverlaySession) bool {
        return self.modules.ocr and self.cfg.ocr_enabled and self.platform.ocr_recognize_async != null;
    }

    pub fn set_ocr_installed(self: *OverlaySession, ready_now: bool) void {
        if (self.modules.ocr == ready_now) return;
        self.modules.ocr = ready_now;
        if (!self.is_active()) return;
        if (!ready_now) self.dismiss_ocr(true);
        self.set_hover(.{}, false);
        self.key_focus = false;
        self.pressed = .none;
        self.popup = .{};
        self.dirty_popup = true;
        self.dirty_toolbar = true;
        self.dirty_layers = true;
        self.flush_layers();
    }

    // Build current PropBarState reflecting either a picked annotation or active tool defaults.
    fn current_prop_state(self: *const OverlaySession) toolbar.PropBarState {
        if (self.picked_anno) |idx| {
            if (idx < self.annotations.items.items.len) {
                const a = &self.annotations.items.items[idx];
                const movable = a.tool != .text or a.text_utf8.items.len != 0;
                return .{
                    .tool = a.tool,
                    .groups = self.groups,
                    .pin_edit = self.pin_edit,
                    .show_ocr = self.has_ocr(),
                    .custom_size = a.custom_size,
                    .zoom = a.lens_zoom_milli,
                    .zoom_limit = if (a.tool == .lens) a.lens(self.selection).limit else 6000,
                    .can_front = movable and idx + 1 < self.annotations.items.items.len,
                    .can_back = movable and idx > 0,
                    .size_index = a.size_index,
                    .picked_color = a.color_rgb,
                    .custom_color = self.custom_color,
                    // A custom swatch may have changed since this layer was drawn.
                    .color_index = if (self.color_index < types.PALETTE_SIZE and self.cfg.palette[self.color_index] == a.color_rgb) self.color_index else if (a.color_rgb == self.custom_color) types.PALETTE_SIZE else self.color_index,
                    .fill_style = a.fill_style,
                    .line_style = a.line_style,
                    .uniform_arrow = a.uniform_arrow,
                    .random_mosaic = a.mosaic_seed != 0,
                    .marker_alpha = a.alpha,
                    .text_style = a.text_style,
                    .family = a.family,
                    .caption_frame = a.caption_frame,
                    .caption_tail = a.caption_tail,
                    .has_picked = true,
                    .sampling_color = self.sampling_color,
                };
            }
        }
        return .{
            .tool = self.active_tool,
            .groups = self.groups,
            .pin_edit = self.pin_edit,
            .show_ocr = self.has_ocr(),
            .custom_size = self.custom_sizes[@backingInt(self.active_tool)],
            .zoom = self.lens_zoom_milli,
            .size_index = self.size_index,
            .color_index = self.color_index,
            .custom_color = self.custom_color,
            .fill_style = self.fill_style,
            .line_style = self.line_style,
            .uniform_arrow = self.cfg.uniform_arrow,
            .random_mosaic = self.random_mosaic,
            .marker_alpha = self.marker_alpha,
            .text_style = self.text_style,
            .family = self.family,
            .caption_frame = if (self.active_tool == .number) self.caption_frame else self.text_background,
            .caption_tail = self.caption_tail,
            .has_picked = false,
            .sampling_color = self.sampling_color,
        };
    }

    // Translate desktop pixels to the display-local coordinates used by the editor.
    fn locate_pointer(self: *const OverlaySession, event: *types.PointerEvent) bool {
        for (self.displays.displays[0..@intCast(self.displays.count)], 0..) |d, i| {
            if (!d.bounds.contains(event.x, event.y)) continue;
            event.display_index = @intCast(i);
            event.x -= d.bounds.left;
            event.y -= d.bounds.top;
            return true;
        }
        return false;
    }

    // Start a new interactive capture session across all monitors.
    pub fn begin(self: *OverlaySession, color_pick_only: bool, ocr_show: bool, ocr_copy: bool) bool {
        if (self.phase != .idle) return false;
        if ((ocr_show or ocr_copy) and !self.has_ocr()) return false;
        const cap_begin = self.platform.capture_begin orelse return false;

        // The native host can now choose a small live tile instead of a full capture.
        self.color_pick_only = color_pick_only;
        self.picker_click = .idle;
        self.picker_length = 0;
        self.picker_ready = false;
        self.displays = .{};
        if (!cap_begin(self.platform.context, &self.displays) or self.displays.count <= 0) {
            self.color_pick_only = false;
            return false;
        }

        self.phase = .choosing;
        self.pin_edit = false;
        self.pin_offset = .{};
        self.size_editor = null;
        self.badge_rect = .{};
        self.magnifier_rect = .{};
        self.bar_position = null;
        self.bar_grab = null;
        self.rotation = .{};
        self.resize_fraction = .{ 0, 0 };
        self.snap_manual = false;
        self.pending_action = .none;
        self.groups = if (self.cfg.remember_tools) .{
            .shape = @fromBackingInt(@intCast(self.cfg.shape_tool)),
            .brush = @fromBackingInt(@intCast(self.cfg.brush_tool)),
            .stroke = self.cfg.stroke_choice,
        } else .{};
        self.line_style = @fromBackingInt(@intCast(self.groups.stroke % 3));
        if (self.groups.stroke >= 3) self.cfg.uniform_arrow = self.groups.stroke >= 6;
        self.popup = .{};
        self.sliding = false;
        self.pressed = .none;
        self.recent_brush = null;
        self.handle_size = 0;
        self.canvas_area = .{};
        self.canvas_bounds = .{};
        self.damage = null;
        self.custom_sizes = @splat(0);
        self.text_style = if (self.cfg.remember_tools) self.cfg.text_style else annotation.TEXT_SHADOW;
        self.cursor = .{};
        self.alt_held = false;
        self.alt_drag = false;
        self.resize_anno = .none;
        self.ocr_after_select = ocr_show or ocr_copy;
        self.ocr_copy_directly = ocr_copy;
        self.sampling_color = false;
        self.show_hex = self.cfg.picker_hex_default;
        self.active_display = 0;
        self.selection = .{};
        self.snap_count = 0;
        self.snap_index = 0;
        // Keep the tool the user picked last time preselected for the next capture.
        self.active_tool = if (self.cfg.remember_tools and self.cfg.last_tool <= @backingInt(ToolKind.star))
            @fromBackingInt(@intCast(self.cfg.last_tool))
        else
            .none;
        // Keep the thickness the user picked last time as well.
        if (self.cfg.remember_tools) {
            self.size_index = if (self.cfg.last_size <= 12) self.cfg.last_size else 1;
            if (self.cfg.last_custom_size > 0)
                self.custom_sizes[@intCast(self.cfg.last_tool)] = self.cfg.last_custom_size;
        }
        self.picked_anno = null;
        self.typing_text = false;
        self.key_focus = false;
        self.hover = .{};
        self.tooltip_visible = false;
        self.clear_live_anno();
        self.clear_edit_snapshot();
        self.annotations.clear(self.allocator);
        self.clear_families();
        self.last_badge_w = -1;
        self.last_badge_h = -1;

        self.stream.session +%= 1;
        self.emit(.begin, 0);
        if (self.suppress_first_frame) return true;
        self.setup_initial_layers();
        self.dirty_layers = true;
        // Snap before presenting when the host has a desktop cursor. Otherwise
        // let the first real pointer event supply the magnifier's coordinates.
        self.dirty_magnifier = false;
        if (self.displays.has_cursor) {
            const pt = self.displays.cursor;
            var event = types.PointerEvent{ .x = pt.x, .y = pt.y };
            if (self.locate_pointer(&event)) {
                self.active_display = event.display_index;
                self.on_pointer(&event);
                return true;
            }
        }
        self.flush_layers();
        return true;
    }

    // Present the pin and controls together, without a desktop capture or a dimmed first frame.
    pub fn begin_pin_edit(self: *OverlaySession, frame: Rect) bool {
        if (frame.is_empty() or self.is_active()) return false;
        self.suppress_first_frame = true;
        const opened = self.begin(false, false, false);
        self.suppress_first_frame = false;
        if (!opened) return false;
        const disp = &self.displays.displays[0];
        if (frame.left < 0 or frame.top < 0 or frame.right > disp.pixel_width or frame.bottom > disp.pixel_height) {
            self.cancel();
            return false;
        }
        self.pin_edit = true;
        self.active_tool = .none;
        self.phase = .editing;
        self.selection = frame;
        self.setup_initial_layers();
        self.dirty_magnifier = false;
        self.emit(.selection, 0);
        self.dirty_layers = true;
        self.dirty_toolbar = true;
        self.dirty_badge = true;
        self.flush_layers();
        return true;
    }

    // Losing a monitor is different from a genuine gap in the desktop.
    // Interactive and display-ID captures select a usable screen separately.
    pub fn requires_display(self: *const OverlaySession, bounds: Rect) bool {
        return switch (self.capture_target) {
            .none => false,
            .desktop => true,
            .region => |area| !area.intersect(bounds).is_empty(),
        };
    }

    // A host may ask for the next confirmed selection or request physical
    // desktop pixels immediately. A direct read never presents the overlay.
    pub fn capture_to(self: *OverlaySession, full: bool, requested: ?*const Rect, sink: CaptureSink, ctx: ?*anyopaque) bool {
        if (self.is_active() or (full and requested != null)) return false;
        self.capture_target = if (requested) |r| .{ .region = r.* } else if (full) .desktop else .none;
        self.suppress_first_frame = self.capture_target != .none;
        const opened = self.begin(false, false, false);
        self.capture_target = .none;
        self.suppress_first_frame = false;
        if (!opened) return false;
        if (full or requested != null) {
            var desktop = Rect{};
            const screens = self.displays.displays[0..@intCast(self.displays.count)];
            for (screens) |d| desktop = desktop.unite(d.bounds);
            const box = if (requested) |r| r.* else desktop;
            if (box.is_empty() or !box.intersect(desktop).equals(box)) {
                self.cancel();
                return false;
            }
            for (screens, 0..) |d, index| {
                if (!box.intersect(d.bounds).equals(box)) continue;
                if (box.right - d.bounds.left > d.pixel_width or box.bottom - d.bounds.top > d.pixel_height) {
                    self.cancel();
                    return false;
                }
                self.active_display = @intCast(index);
                self.selection = .{ .left = box.left - d.bounds.left, .top = box.top - d.bounds.top, .right = box.right - d.bounds.left, .bottom = box.bottom - d.bounds.top };
                self.emit(.selection, 0);
                self.sink = sink;
                self.sink_ctx = ctx;
                const session = self.stream.session;
                self.finish_copy(.direct);
                if (self.is_active() and self.stream.session == session) self.close_capture(.failure);
                return true;
            }
            // Mixed monitors have no shared transfer function. Compose the
            // same tone-mapped desktop used for the SDR preview.
            const w: usize = @intCast(box.width());
            const h: usize = @intCast(box.height());
            if (w * h > 128 * 1024 * 1024) {
                self.cancel();
                return false;
            }
            const image = self.allocator.alloc(u32, w * h) catch {
                self.cancel();
                return false;
            };
            defer self.allocator.free(image);
            @memset(image, 0xff000000);
            var any = false;
            for (screens, 0..) |d, index| {
                const part = box.intersect(d.bounds);
                if (part.is_empty()) continue;
                self.active_display = @intCast(index);
                const cpu = self.ensure_cpu_pixels() orelse {
                    self.cancel();
                    return false;
                };
                if (part.right - d.bounds.left > cpu.pixel_width or part.bottom - d.bounds.top > cpu.pixel_height) {
                    self.cancel();
                    return false;
                }
                const width: usize = @intCast(part.width());
                const pitch: usize = @intCast(cpu.stride_pixels);
                const dx: usize = @intCast(part.left - box.left);
                const sx: usize = @intCast(part.left - d.bounds.left);
                var y = part.top;
                while (y < part.bottom) : (y += 1) {
                    const iy: usize = @intCast(y - d.bounds.top);
                    const oy: usize = @intCast(y - box.top);
                    @memcpy(image[oy * w + dx ..][0..width], cpu.pixels_bgra.?[iy * pitch + sx ..][0..width]);
                }
                any = true;
            }
            if (any) {
                self.active_display = -1;
                self.selection = box;
                self.emit(.selection, 0);
                self.emit(.output, @backingInt(toolbar.ToolbarButtonId.action_ok));
            }
            self.cancel();
            if (!any) return false;
            _ = sink(ctx, -1, box, image.ptr, null, 0, .copy, false);
            return true;
        }
        self.sink = sink;
        self.sink_ctx = ctx;
        return true;
    }

    // Cancel and close the active capture overlay, releasing capture memory.
    pub fn cancel(self: *OverlaySession) void {
        self.close_capture(.cancel);
    }

    fn close_capture(self: *OverlaySession, action: types.CaptureAction) void {
        if (self.phase == .idle) return;
        self.set_hover(.{}, false);
        self.dismiss_ocr(true);
        self.emit(.end, 0);
        self.phase = .idle;
        self.color_pick_only = false;
        self.sampling_color = false;
        self.pressed = .none;
        self.picked_anno = null;
        self.recent_brush = null;
        self.typing_text = false;
        self.ime_active = false;
        self.number_editor = null;
        self.clear_live_anno();
        self.clear_edit_snapshot();
        self.annotations.clear(self.allocator);
        self.clear_families();
        if (self.platform.capture_end) |end_fn| {
            end_fn(self.platform.context);
        }
        const was_scroll_editor = self.stitch_canvas.len != 0;
        self.release_surfaces();
        if (was_scroll_editor) self.finish_scroll(action);
        if (self.sink) |notify| {
            const ctx = self.sink_ctx;
            self.sink = null;
            self.sink_ctx = null;
            _ = notify(ctx, self.active_display, self.selection, null, null, 0, action, false);
        }
    }

    // Bind captured GPU background textures and solid dim/frame colors once per display.
    fn setup_initial_layers(self: *OverlaySession) void {
        const layer_get = self.platform.layer_get orelse return;
        const bind_tex = self.platform.layer_bind_texture;
        const set_solid = self.platform.layer_set_solid;
        const set_box = self.platform.layer_set_box;
        const frame_bgra = 0xFF000000 | ui_style.UiPalette.from_theme(self.cfg.is_dark()).frame_blue;

        var d_idx: i32 = 0;
        while (d_idx < self.displays.count) : (d_idx += 1) {
            const disp = &self.displays.displays[@intCast(d_idx)];
            const local_full = Rect{ .left = 0, .top = 0, .right = disp.pixel_width, .bottom = disp.pixel_height };

            const bg = layer_get(self.platform.context, d_idx, .background);
            if (bind_tex) |fn_bind| {
                if (disp.native_texture != null) {
                    fn_bind(self.platform.context, bg, disp.native_texture, disp.pixel_width, disp.pixel_height);
                }
            }
            if (set_box) |fn_box| fn_box(self.platform.context, bg, local_full, 255, true);

            const dim_kinds = [_]types.LayerKind{ .dim_top, .dim_bottom, .dim_left, .dim_right };
            for (dim_kinds) |k| {
                const h = layer_get(self.platform.context, d_idx, k);
                if (set_solid) |fn_solid| fn_solid(self.platform.context, h, DIM_PREMUL_BGRA);
                if (set_box) |fn_box| fn_box(self.platform.context, h, if (k == .dim_top) local_full else .{}, 255, k == .dim_top and !self.color_pick_only and !self.pin_edit);
            }

            const frame_kinds = [_]types.LayerKind{ .frame_top, .frame_bottom, .frame_left, .frame_right };
            for (frame_kinds) |k| {
                const h = layer_get(self.platform.context, d_idx, k);
                if (set_solid) |fn_solid| fn_solid(self.platform.context, h, frame_bgra);
                if (set_box) |fn_box| fn_box(self.platform.context, h, .{}, 255, false);
            }

            const hidden_kinds = [_]types.LayerKind{ .canvas, .handles, .toolbar, .propbar, .magnifier, .size_badge, .tooltip, .direction, .popup };
            for (hidden_kinds) |k| {
                const h = layer_get(self.platform.context, d_idx, k);
                if (set_box) |fn_box| fn_box(self.platform.context, h, .{}, 255, false);
            }
        }
    }

    fn selectable(r: Rect) bool {
        return r.width() >= 4 and r.height() >= 4;
    }

    // A click can overtake a pending move. Never expand a stale preview to
    // an unseen parent window or the whole display.
    fn snap_at(self: *const OverlaySession, p: Point) Rect {
        if (self.snap_count == 0) return .{};
        // A window behind a different foreground window can still contain
        // the press point. Only accept a recent preview at the click position.
        if (self.platform.snap_query_async != null and !self.snap_manual and
            (@abs(self.snap_point.x - p.x) > 3 or @abs(self.snap_point.y - p.y) > 3)) return .{};
        const chosen = self.snap_rects[self.snap_index];
        return if (chosen.contains(p.x, p.y)) chosen else .{};
    }

    // Receive asynchronous window/element snap rectangles from platform backend.
    pub fn on_snap_result(self: *OverlaySession, display_index: i32, rects: [*]const Rect, count: i32) void {
        if (self.phase != .choosing or self.size_editor != null or self.color_pick_only or display_index != self.active_display) return;
        const limit: usize = @intCast(@min(@max(count, 0), types.MAX_SNAP_RECTS));
        var n: usize = 0;
        for (rects[0..limit]) |r| {
            if (!selectable(r)) continue;
            // Overlapping siblings aren't parents. The wheel only expands the box.
            if (n > 0 and !r.intersect(self.snap_rects[n - 1]).equals(self.snap_rects[n - 1])) continue;
            self.snap_rects[n] = r;
            n += 1;
        }
        self.snap_point = self.cursor;
        self.snap_count = n;
        self.snap_index = 0;
        if (self.snap_manual) {
            self.snap_manual = false;
            for (self.snap_rects[0..n], 0..) |r, i| {
                if (r.equals(self.selection)) {
                    self.snap_index = i;
                    self.snap_manual = true;
                    break;
                }
            }
        }
        self.selection = if (n > 0) self.snap_rects[self.snap_index] else .{};
        self.dirty_layers = true;
        self.dirty_badge = true;
        self.flush_layers();
    }

    fn clear_pressed(self: *OverlaySession) void {
        if (self.pressed == .none) return;
        self.pressed = .none;
        self.set_hover(.{}, false);
        self.dirty_toolbar = true;
    }

    // Losing capture is not a click. Finish edits at the last valid
    // canvas point without confirming a selection or a toolbar action.
    pub fn interrupt_pointer(self: *OverlaySession) void {
        if (self.phase == .idle) return;
        self.text_cursor.dragging = false;
        self.picker_click = .idle;
        self.popup.grab = null;
        self.clear_pressed();
        self.bar_grab = null;
        if (self.sliding) self.end_slider();
        self.finish_drag(false);
        self.flush_layers();
    }

    // Handle normalized pointer events from any per-display overlay window.
    pub fn on_pointer(self: *OverlaySession, input: *const types.PointerEvent) void {
        var normalized = input.*;
        const event = &normalized;
        if (self.phase == .idle) return;
        if (event.display_index < 0 or event.display_index >= self.displays.count) return;

        // Captured drags still arrive in the window where the press began.
        // Only a standalone picker may cross displays during the gesture.
        if (self.color_pick_only and self.picker_click == .held and (event.kind == .move or event.kind == .up)) {
            const d = &self.displays.displays[@intCast(event.display_index)];
            if (event.x < 0 or event.y < 0 or event.x >= d.pixel_width or event.y >= d.pixel_height) {
                normalized.x +|= d.bounds.left;
                normalized.y +|= d.bounds.top;
                if (!self.locate_pointer(&normalized)) {
                    if (event.kind == .up) self.picker_click = .idle;
                    return;
                }
            }
        }

        self.alt_held = event.modifiers & types.MOD_ALT != 0;
        // A reused window can receive a double-click as the first press
        // of a new capture. Selection and controls still need that press.
        if (event.kind == .double_click and !self.color_pick_only and (self.phase == .choosing or self.alt_held or event.modifiers & types.MOD_CTRL != 0 or
            self.over_bar(.{ .x = event.x, .y = event.y }) or self.popup.count != 0 or self.size_editor != null))
        {
            normalized.kind = .down;
        }

        // A new drag cannot release an earlier toolbar press.
        if (self.pressed != .none and event.kind == .down) {
            self.clear_pressed();
            if (event.display_index != self.active_display) self.flush_layers();
        }

        if (event.kind == .down) self.resize_fraction = .{ 0, 0 };
        if (self.phase == .choosing and self.size_editor == null and event.display_index != self.active_display) {
            self.setup_initial_layers();
            self.selection = .{};
            self.last_badge_w = -1;
            self.last_badge_h = -1;
            self.dirty_layers = true;
            self.active_display = event.display_index;
            self.picker_ready = false;
            self.snap_count = 0;
            self.snap_manual = false;
            self.snap_index = 0;
        }
        if (event.display_index != self.active_display) {
            if (event.kind == .down) self.text_cursor.dragging = false;
            if (event.kind == .up and event.button == .left) return self.interrupt_pointer();
            if (event.kind == .move and (self.hover.item != .none or self.popup.hover != null)) {
                if (self.popup.hover != null) {
                    self.popup.hover = null;
                    self.dirty_popup = true;
                }
                self.set_hover(.{}, false);
                self.flush_layers();
            }
            return;
        }

        self.original_cursor = self.cursor;
        self.cursor = .{ .x = event.x, .y = event.y };
        defer if (event.kind == .move and self.phase != .idle) self.emit_input(.motion, 0, event.modifiers, 0);
        if (self.stream.mask != 0 and event.kind != .move) {
            const detail = @as(u32, @intCast(@backingInt(event.kind))) | (@as(u32, @intCast(@backingInt(event.button))) << 8);
            self.emit_input(.pointer, detail, event.modifiers, event.wheel_delta_y);
        }
        if (self.color_pick_only) {
            // Sample on release. A double click from a reused window may
            // start a new session, so suppress only a completed pair here.
            if (event.button == .left) {
                switch (event.kind) {
                    .down => self.picker_click = .held,
                    .double_click => self.picker_click = if (self.picker_click == .released) .idle else .held,
                    .up => if (self.picker_click == .held) {
                        self.picker_click = .released;
                        self.copy_cursor_color();
                    },
                    else => {},
                }
            } else if (event.kind == .down) {
                if (event.button == .right) return self.cancel();
                if (event.button == .middle) self.copy_cursor_color();
            }
            self.dirty_magnifier = true;
            self.flush_layers();
            return;
        }
        if (self.number_editor != null) {
            if (event.kind == .wheel) return;
            if (event.kind == .down) {
                self.end_number(event.button != .right);
                if (event.button == .right) return self.flush_layers();
            }
        }
        if (self.bar_grab) |*grab| {
            if (event.kind == .move or event.kind == .up) {
                // A click in the gap must not detach the bars from the selection.
                if (!grab.moved and @abs(event.x - self.drag_anchor.x) < 4 and @abs(event.y - self.drag_anchor.y) < 4) {
                    if (event.kind == .up) self.bar_grab = null;
                    return;
                }
                grab.moved = true;
                self.bar_position = .{ .x = event.x - grab.offset.x, .y = event.y - grab.offset.y };
                if (event.kind == .up) self.bar_grab = null;
            } else if (event.kind == .down and event.button == .right) {
                self.bar_position = grab.before;
                self.bar_grab = null;
            } else return;
            self.dirty_layers = true;
            self.flush_layers();
            return;
        }
        if (self.size_editor) |*panel| {
            if (event.kind == .down) {
                if (event.button != .left or !panel.rect.contains(event.x, event.y)) {
                    self.close_size_editor(false);
                } else {
                    for (0..6) |i| {
                        if (!panel.item(i).contains(event.x, event.y)) continue;
                        if (i < 4) panel.select(i) else self.close_size_editor(i == 5);
                        break;
                    }
                }
                self.dirty_popup = true;
                self.flush_layers();
            }
            return;
        }
        if (self.popup.count > 0) {
            const prev = self.popup.hover;
            const first = self.popup.first;
            const grab = self.popup.grab;
            if (self.popup.pointer(event)) {
                if (prev == self.popup.hover and first == self.popup.first and grab == self.popup.grab) return;
            } else {
                if (event.kind == .up) return;
                if (event.button == .left) {
                    if (self.popup.hit(event.x, event.y)) |i| self.choose_popup(i);
                }
                self.popup = .{};
            }
            self.update_popup_hover(false);
            self.flush_layers();
            return;
        }
        if (self.sliding) {
            if (event.kind == .move or event.kind == .up) self.move_slider(event.x);
            if (event.kind == .up or (event.kind == .down and event.button == .right)) self.end_slider();
            self.flush_layers();
            return;
        }
        if (self.text_cursor.dragging) {
            self.text_cursor.dragging = event.kind == .move;
            if ((event.kind == .move or event.kind == .up) and self.is_editing_text()) {
                self.place_text_cursor(true);
                self.flush_layers();
                return;
            }
        }

        switch (event.kind) {
            .move => self.handle_pointer_move(event),
            .down => self.handle_pointer_down(event),
            .up => self.handle_pointer_up(event),
            .double_click => self.handle_double_click(),
            .wheel => self.handle_wheel(event),
        }

        if (self.phase != .idle) self.flush_layers();
    }

    // A click, a typed region and a keyboard command all lock the same preview.
    fn accept_selection(self: *OverlaySession, explicit_command: bool) void {
        self.phase = .editing;
        self.emit(.selection, 0);
        self.dirty_layers = true;
        self.dirty_toolbar = true;
        self.dirty_badge = true;
        const action = self.pending_action;
        self.pending_action = .none;
        const ocr = self.ocr_after_select;
        self.ocr_after_select = false;
        if (explicit_command) return;
        switch (action) {
            .save => _ = self.finish_quick_save(),
            .copy => self.finish_copy(.interactive),
            .gif => self.finish_record(true),
            .record => self.finish_record(self.cfg.rec_format == .gif),
            .long => self.finish_long_capture(),
            .none => if (ocr) self.finish_ocr(self.ocr_copy_directly),
        }
    }

    fn accept_preview(self: *OverlaySession, explicit_command: bool) bool {
        if (self.phase == .editing) return true;
        if (self.phase != .choosing) return false;
        const r = self.snap_at(self.cursor);
        if (r.is_empty()) return false;
        self.selection = r;
        self.accept_selection(explicit_command);
        return self.phase == .editing;
    }

    fn open_size_editor(self: *OverlaySession) void {
        const d = &self.displays.displays[@intCast(self.active_display)];
        const full = Rect{ .right = d.pixel_width, .bottom = d.pixel_height };
        const rect = if (self.phase == .choosing) self.snap_at(self.cursor) else self.selection;
        self.size_editor = toolbar.SizeEditor.open(if (rect.is_empty()) full else rect, full, d.scale_factor);
        self.dirty_popup = true;
    }

    fn close_size_editor(self: *OverlaySession, apply: bool) void {
        const panel = self.size_editor.?;
        self.size_editor = null;
        self.dirty_popup = true;
        if (apply) {
            const d = &self.displays.displays[@intCast(self.active_display)];
            self.selection = panel.value(.{ .right = d.pixel_width, .bottom = d.pixel_height });
            self.rotation = .{};
            self.dirty_canvas = true;
            self.accept_selection(false);
        } else if (self.phase == .choosing) {
            self.handle_pointer_move(&.{ .kind = .move, .display_index = self.active_display, .x = self.cursor.x, .y = self.cursor.y });
        }
    }

    // Repaint only the row whose highlight changed. Nothing is scheduled while
    // the pointer stays inside one control, even for a high-rate mouse.
    fn set_hover(self: *OverlaySession, next: toolbar.Hover, immediate: bool) void {
        self.key_focus = false;
        if (self.hover.rect.equals(next.rect) and std.meta.eql(self.hover.item, next.item)) return;
        self.hover_main = self.hover_main or self.hover.button() != next.button();
        self.hover_prop = self.hover_prop or self.hover.property() or next.property();
        self.hover = next;
        const enabled = next.item != .none and self.pressed == .none;
        const show_now = enabled and (immediate or self.platform.tooltip_timer == null);
        self.dirty_tooltip = self.dirty_tooltip or self.tooltip_visible or show_now;
        self.tooltip_visible = show_now;
        if (self.platform.tooltip_timer) |timer| timer(self.platform.context, if (enabled and !show_now) 450 else 0);
    }

    fn update_popup_hover(self: *OverlaySession, immediate: bool) void {
        self.dirty_popup = true;
        // Opacity and command rows already show their labels.
        if (!self.popup.opacity and self.popup.commands[0] == .none and self.popup.families.len == 0) {
            if (self.popup.hover) |i| return self.set_hover(.{ .rect = self.popup.item(i), .item = .{ .variant = @intCast(i) } }, immediate);
        }
        self.set_hover(.{}, false);
    }

    pub fn show_tooltip(self: *OverlaySession) void {
        if (self.phase != .editing or self.hover.item == .none or self.pressed != .none or self.tooltip_visible) return;
        self.tooltip_visible = true;
        self.dirty_tooltip = true;
        self.flush_layers();
    }

    fn actions(self: *const OverlaySession) toolbar.Actions {
        return .{
            .undo = self.annotations.can_undo(),
            .redo = self.annotations.can_redo(),
            .capture_region = self.capture_region() != null,
            .platform = self.platform,
        };
    }

    pub fn accepts(self: *const OverlaySession, id: toolbar.ToolbarButtonId) bool {
        if (!toolbar.Actions.visible(id, self.pin_edit, self.has_ocr())) return false;
        // Grouped tools and hosts without layers may have no button rectangle.
        return toolbar.button_to_tool(id) != null or self.actions().enabled(id);
    }

    // Keep Tab order in sync with the real rows, including layer controls
    // before the width presets and the sampler after the last color.
    fn step_focus(self: *OverlaySession, backwards: bool) void {
        const bar = &self.tb_layout;
        const state = self.current_prop_state();
        const available = self.actions();
        var rects = bar.button_rects ++ bar.size_rects ++ [_]Rect{bar.slider} ++ bar.action_rects ++ bar.color_rects;
        std.sort.insertion(Rect, rects[bar.button_rects.len..], {}, struct {
            fn left(_: void, a: Rect, b: Rect) bool {
                return a.left < b.left;
            }
        }.left);
        var i: usize = if (backwards) 0 else rects.len - 1;
        if (self.key_focus) {
            for (rects, 0..) |rect, index| {
                if (rect.equals(self.hover.rect)) {
                    i = index;
                    break;
                }
            }
        }
        for (0..rects.len) |_| {
            i = (i + if (backwards) rects.len - 1 else 1) % rects.len;
            const r = rects[i];
            if (r.is_empty()) continue;
            const h = bar.hover_at(r.left, r.top);
            switch (h.item) {
                .none => continue,
                .button => |id| if (!available.enabled(id)) continue,
                .action => |id| if (state.disabled(id)) continue,
                .slider => if (!state.slider_enabled()) continue,
                else => {},
            }
            self.set_hover(h, true);
            self.key_focus = true;
            break;
        }
    }

    fn focus_key(self: *OverlaySession, event: *const types.KeyEvent) bool {
        const down = event.key == .down;
        const activate = event.key == .enter or event.virtual_key == 32;
        if (self.hover.item == .slider) {
            const state = self.current_prop_state();
            const limits = state.size_range();
            if (event.virtual_key == 36 or event.virtual_key == 35) {
                self.adjust_size(state, limits[@intFromBool(event.virtual_key == 35)]);
            } else if (event.key == .left or event.key == .right) {
                self.step_size(if (event.key == .left) -1 else 1);
            } else return activate;
            return true;
        }
        if (!activate and !down) return false;
        switch (self.hover.item) {
            .button => |id| {
                if (!down) {
                    self.trigger_toolbar_button(id);
                    return true;
                }
                const tool = toolbar.button_to_tool(id) orelse return false;
                const target = toolbar.PropBarState{ .tool = tool };
                if (target.variant_count() == 0) return false;
                const current = self.current_prop_state().tool;
                for (0..target.variant_count()) |i| {
                    if (target.variant_tool(@intCast(i)) == current) break;
                } else {
                    self.select_tool(tool);
                    self.flush_layers();
                }
                self.trigger_prop_action(.variants);
            },
            .action => |id| {
                if (down and id != .variants and id != .opacity and id != .select_font) return false;
                self.trigger_prop_action(id);
            },
            .size => |i| if (activate) self.apply_size_preset(i) else return false,
            .color => |i| if (activate) self.apply_color_swatch(i) else return false,
            else => return false,
        }
        if (self.popup.count != 0) self.set_hover(.{}, false);
        return true;
    }

    pub fn hotkey(self: *const OverlaySession, slot: usize) []const u8 {
        return self.cfg.effective_key(&self.temporary, slot);
    }

    pub fn pin_shortcut(self: *const OverlaySession) config.Hotkey {
        return config.Hotkey.parse(self.hotkey(@backingInt(config.HotkeySlot.pin))) orelse .{};
    }

    // The host releases its global keys while the overlay has focus. The
    // pin key still acts on a preview or a color, as in the original picker.
    noinline fn matches(self: *const OverlaySession, event: *const types.KeyEvent, slot: config.HotkeySlot) bool {
        if (event.virtual_key == 0) return false;
        const key = config.Hotkey.parse(self.hotkey(@backingInt(slot))) orelse return false;
        return key.key == event.virtual_key and key.modifiers == event.modifiers;
    }

    // Handle normalized keyboard events while capturing or editing.
    pub fn on_key(self: *OverlaySession, event: *const types.KeyEvent) void {
        if (self.phase == .idle) return;
        self.alt_held = event.modifiers & types.MOD_ALT != 0;
        if (!event.is_down) return;
        self.emit_input(.key, @intCast(@backingInt(event.key)), event.modifiers, 0);
        // Only the standalone picker remembers its format and stays open.
        if (self.size_editor == null and (self.color_pick_only or self.phase == .choosing or self.phase == .dragging_select)) {
            if (event.virtual_key == 0x10 or event.key == .tab) {
                self.show_hex = !self.show_hex;
                if (self.color_pick_only) self.cfg.picker_hex_default = self.show_hex;
                self.dirty_magnifier = true;
                return self.flush_layers();
            }
            var key = event.*;
            // Shift can stay held for C, but Shift+F8 and F8 are distinct.
            if (key.modifiers == types.MOD_SHIFT and key.virtual_key <= 'Z') key.modifiers = 0;
            if ((self.color_pick_only and (key.key == .enter or self.matches(event, .pin))) or self.cfg.editor_binding(&key) == .color) {
                self.copy_cursor_color();
                if (self.color_pick_only) {
                    self.dirty_magnifier = true;
                    self.flush_layers();
                }
                return;
            }
            if (self.color_pick_only) {
                if (event.key == .escape) self.cancel();
                return;
            }
        }
        const ctrl_or_cmd = (event.modifiers & (types.MOD_CTRL | types.MOD_SUPER)) != 0;
        const shift = (event.modifiers & types.MOD_SHIFT) != 0;
        if (self.number_editor) |*editor| {
            const a = &self.annotations.items.items[self.picked_anno.?];
            switch (event.key) {
                .enter, .escape => self.end_number(event.key == .enter),
                .a => if (ctrl_or_cmd) {
                    editor.replace = true;
                },
                .backspace, .delete => {
                    a.number_value = if (editor.replace or event.key == .delete) 0 else a.number_value / 10;
                    editor.replace = false;
                },
                else => {
                    if (event.modifiers != 0) return;
                    const digit = toolbar.decimal_digit(event.virtual_key) orelse return;
                    const n = if (editor.replace) 0 else a.number_value;
                    if (n > (std.math.maxInt(u32) - digit) / 10) return;
                    a.number_value = n * 10 + digit;
                    editor.replace = false;
                },
            }
            self.place_caption(a);
            self.dirty_canvas = true;
            return self.flush_layers();
        }

        if (self.bar_grab) |grab| {
            if (event.key == .escape) {
                self.bar_position = grab.before;
                self.bar_grab = null;
                self.dirty_layers = true;
                self.flush_layers();
            }
            return;
        }
        if (self.size_editor) |*panel| {
            switch (event.key) {
                .enter, .escape => self.close_size_editor(event.key == .enter),
                else => panel.input(event.key, event.virtual_key, shift),
            }
            self.dirty_popup = true;
            self.flush_layers();
            return;
        }
        if (self.popup.count != 0) {
            switch (event.key) {
                .escape => self.popup = .{},
                .up, .down => self.step_popup(event.key == .down),
                .enter => {
                    self.choose_popup(self.popup.hover orelse self.popup.selected);
                    self.popup = .{};
                },
                else => return,
            }
            self.update_popup_hover(true);
            self.flush_layers();
            return;
        }
        if (self.sliding) {
            if (event.key == .escape) self.end_slider();
            self.flush_layers();
            return;
        }
        if (self.sampling_color) {
            if (event.key == .escape) {
                self.sampling_color = false;
                self.dirty_toolbar = true;
                self.flush_layers();
            }
            return;
        }
        // Return still belongs to the selected text after moving it.
        // A bare number keeps the ordinary capture shortcuts.
        if (event.key == .enter and self.phase == .editing) {
            if (self.picked_anno) |idx| {
                const a = &self.annotations.items.items[idx];
                if (a.has_text() and (ctrl_or_cmd or !self.empty_caption())) {
                    if (ctrl_or_cmd) {
                        self.discard_draft();
                        self.typing_text = false;
                        self.picked_anno = null;
                        self.dirty_canvas = true;
                        self.dirty_toolbar = true;
                        self.dirty_layers = true;
                        return self.flush_layers();
                    }
                    if (!self.typing_text) {
                        self.begin_typing(idx);
                        self.text_cursor.move(a.text_utf8.items.len, false);
                    }
                    return self.on_text_input("\n");
                }
            }
        }
        var binding = self.cfg.editor_binding(event);
        const typing = self.is_editing_text() and !(self.empty_caption() and
            ((ctrl_or_cmd and binding != .none) or event.key == .enter or event.key == .delete or self.matches(event, .pin)));
        if (ctrl_or_cmd and (binding == .undo or binding == .redo) and self.is_editing_text()) {
            const idx = self.picked_anno.?;
            if (self.annotations.text_history(self.allocator, idx, binding == .redo, self.text_cursor.offset)) |offset| {
                self.text_cursor = .{ .offset = offset, .anchor = offset };
                self.match_swatch(self.annotations.items.items[idx].color_rgb);
                self.dirty_canvas = true;
                self.dirty_toolbar = true;
                self.dirty_layers = true;
                return self.flush_layers();
            }
            if (typing) return;
        }
        if (typing and event.key != .escape and event.key != .enter) {
            const a = &self.annotations.items.items[self.picked_anno.?];
            const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
            const before = self.text_cursor;
            switch (self.text_cursor.key(a, event, self.platform, scale)) {
                .none => return,
                .move => self.dirty_canvas = true,
                .delete => if (!self.replace_text("")) {
                    self.text_cursor = before;
                    return;
                },
            }
            self.flush_layers();
            return;
        }

        if (!typing and self.phase == .editing and self.pressed == .none and !ctrl_or_cmd and event.modifiers & types.MOD_ALT == 0) {
            if (event.virtual_key == 0x5d or (shift and event.virtual_key == 0x79)) {
                self.popup = self.tb_layout.more(self.control_bounds(), self.selection, self.current_prop_state(), self.actions(), self.cfg, self.platform);
                self.update_popup_hover(false);
                return self.flush_layers();
            }
            if (event.key == .tab and event.virtual_key != 0x10) {
                self.step_focus(shift);
                self.flush_layers();
                return;
            }
            if (self.key_focus and self.focus_key(event)) {
                self.flush_layers();
                return;
            }
        }

        if (binding == .none and !typing and self.pressed == .none) {
            if (self.matches(event, .pin)) {
                binding = .pin;
            } else if (self.pin_edit and self.stitch_canvas.len == 0 and self.matches(event, .toggle_pins)) return self.toggle_pins();
        }
        if (binding != .none) {
            self.set_hover(.{}, false);
            switch (binding) {
                .all => if (!self.pin_edit and (self.phase == .choosing or self.phase == .editing)) {
                    const disp = &self.displays.displays[@intCast(self.active_display)];
                    self.rotation = .{};
                    self.selection = .{ .right = disp.pixel_width, .bottom = disp.pixel_height };
                    self.accept_selection(false);
                },
                .size => if (!self.pin_edit and (self.phase == .choosing or self.phase == .editing)) self.open_size_editor(),
                .none, .color => {},
                else => {
                    if ((binding == .undo or binding == .redo) and self.phase != .editing) return;
                    if ((binding == .ocr or binding == .ocr_copy) and !self.has_ocr()) return;
                    if ((binding == .record or binding == .gif) and !self.platform.can_record()) return;
                    if (!self.accept_preview(true)) return;
                    if (binding == .copy) {
                        self.finish_copy(.interactive);
                    } else if (binding == .gif) {
                        self.finish_record(true);
                    } else {
                        for (toolbar.button_keys, 0..) |action, i| {
                            if (action != binding) continue;
                            const id: toolbar.ToolbarButtonId = @fromBackingInt(@intCast(i));
                            // Repeating a tool shortcut keeps it selected.
                            if (toolbar.button_to_tool(id)) |tool| {
                                if (self.active_tool != tool) self.select_tool(tool);
                            } else self.trigger_toolbar_button(id);
                            break;
                        }
                    }
                },
            }
            self.flush_layers();
            return;
        }

        if (event.key == .escape or event.key == .enter) self.set_hover(.{}, false);
        switch (event.key) {
            .escape => self.unwind_or_cancel(false),
            .enter => {
                const auto = self.phase == .choosing and (self.ocr_after_select or self.pending_action != .none);
                if (self.accept_preview(false) and !auto and !self.selection.is_empty()) self.confirm_image();
            },
            .a, .s, .d, .w, .left, .right, .up, .down => {
                const key = event.key;
                if ((key == .a or key == .s or key == .d or key == .w) and (ctrl_or_cmd or event.modifiers & types.MOD_ALT != 0)) return;
                const step: i32 = if (shift and !ctrl_or_cmd) 10 else 1;
                const dx: i32 = if (key == .left or key == .a) -step else if (key == .right or key == .d) step else 0;
                const dy: i32 = if (key == .up or key == .w) -step else if (key == .down or key == .s) step else 0;
                if (self.key_focus) self.set_hover(.{}, false);
                self.nudge_active(dx, dy, ctrl_or_cmd, shift);
            },
            .backspace, .delete => {
                if (self.phase == .editing) {
                    if (self.picked_anno) |idx| {
                        self.annotations.remove_at(self.allocator, idx) catch return;
                        self.picked_anno = null;
                        self.typing_text = false;
                        self.dirty_canvas = true;
                        self.dirty_toolbar = true;
                        self.dirty_layers = true;
                    }
                }
            },
            else => {},
        }

        if (self.phase != .idle) self.flush_layers();
    }

    fn measure_text(self: *const OverlaySession, anno: *annotation.Annotation) void {
        const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
        anno.measure_text(self.platform, scale);
        self.place_caption(anno);
    }

    fn place_caption(self: *const OverlaySession, a: *annotation.Annotation) void {
        if (a.tool == .number) a.place_caption(self.selection, self.rotation, &self.displays.displays[@intCast(self.active_display)]);
    }

    fn replace_text(self: *OverlaySession, text: []const u8) bool {
        const idx = self.picked_anno.?;
        const was_empty = self.annotations.items.items[idx].text_utf8.items.len == 0;
        const refresh = was_empty or self.annotations.can_redo() or !self.annotations.can_undo();
        if (!self.text_cursor.replace(&self.annotations, idx, self.allocator, text)) return false;
        if (refresh or self.annotations.items.items[idx].text_utf8.items.len == 0) self.dirty_toolbar = true;
        self.measure_text(&self.annotations.items.items[idx]);
        self.dirty_canvas = true;
        return true;
    }

    // Each paste is a separate edit, including single-character pastes.
    pub fn paste_text(self: *OverlaySession, bytes: []const u8) void {
        self.text_cursor.group = .none;
        self.on_text_input(bytes);
        self.text_cursor.group = .none;
    }

    // IME commits and paste replace the current selection at codepoint boundaries.
    pub fn on_text_input(self: *OverlaySession, text_utf8: []const u8) void {
        if (text_utf8.len == 0 or !self.is_editing_text() or self.sliding or self.size_editor != null or
            self.bar_grab != null or self.popup.count != 0 or self.sampling_color or !std.unicode.utf8ValidateSlice(text_utf8)) return;
        if (!self.replace_text(text_utf8)) return;
        self.emit(.text, 0);
        self.flush_layers();
    }

    pub fn toggle_pins(self: *OverlaySession) void {
        const toggle = self.platform.pin_toggle_all orelse return;
        if (self.is_active() and self.pin_edit and self.stitch_canvas.len == 0) {
            if (!self.ready(self.stream.session)) return;
            // Hiding all pins isn't an explicit request to discard an edit.
            if ((self.annotations.can_undo() or self.annotations.can_redo()) and
                !self.confirm_leave(.close, true)) return;
            self.cancel();
        }
        toggle(self.platform.context);
    }

    fn confirm_leave(self: *OverlaySession, source: types.ExitSource, editing: bool) bool {
        const confirm = self.platform.confirm_exit orelse return false;
        const session = self.stream.session;
        return confirm(self.platform.context, source, editing) and self.stream.session == session;
    }

    pub fn can_leave(self: *OverlaySession, source: types.ExitSource, editing: bool) bool {
        const ask = self.cfg.exit_ask;
        if (ask == .both or (source == .esc and ask == .esc_only) or (source == .right and ask == .right_only))
            return self.platform.confirm_exit == null or self.confirm_leave(source, editing);
        return true;
    }

    fn leave(self: *OverlaySession, source: types.ExitSource) void {
        if (self.can_leave(source, self.pin_edit)) self.cancel();
    }

    // An unfinished gesture has its own cancel action. A selected object
    // or a latched drawing tool must never swallow an ordinary exit.
    fn unwind_or_cancel(self: *OverlaySession, right: bool) void {
        // The confirmation dialog can consume the physical button release.
        self.clear_pressed();
        self.text_cursor.dragging = false;
        if (!right and self.ocr_open and self.phase == .editing) {
            self.dismiss_ocr(true);
            return;
        }
        if (self.sampling_color) {
            self.sampling_color = false;
            self.dirty_toolbar = true;
            return;
        }
        if (!right and self.is_editing_text()) {
            self.select_tool(.none);
            return;
        }
        switch (self.phase) {
            .drawing_anno => self.clear_live_anno(),
            .grabbing_endpoint, .moving_anno => {
                if (self.picked_anno) |idx| {
                    if (idx < self.annotations.items.items.len) {
                        if (self.edit_snapshot) |old| {
                            const a = &self.annotations.items.items[idx];
                            a.deinit(self.allocator);
                            a.* = old;
                            self.edit_snapshot = null;
                        }
                    }
                }
                self.clear_edit_snapshot();
            },
            .moving_select, .resizing_select => {
                if (self.pin_edit) self.move_pin(self.pin_before_drag);
                self.selection = self.selection_before_drag;
            },
            .dragging_select => {
                self.phase = .choosing;
                self.selection = self.snap_at(self.cursor);
                self.dirty_magnifier = true;
                self.dirty_layers = true;
                self.dirty_badge = true;
                return;
            },
            else => return self.leave(if (right) .right else .esc),
        }
        self.phase = .editing;
        self.dirty_canvas = true;
        self.dirty_layers = true;
        self.dirty_badge = true;
        self.dirty_toolbar = true;
    }

    // Dragging selects a text object without starting an input session.
    fn is_editing_text(self: *const OverlaySession) bool {
        if (self.phase != .editing or !self.typing_text) return false;
        const idx = self.picked_anno orelse return false;
        return idx < self.annotations.items.items.len and self.annotations.items.items[idx].has_text();
    }

    fn empty_caption(self: *const OverlaySession) bool {
        const idx = self.picked_anno orelse return false;
        const a = &self.annotations.items.items[idx];
        return a.tool == .number and a.text_utf8.items.len == 0;
    }

    // Constrain end point relative to start when Shift is held (square or 45-degree angle).
    fn constrain_end_point(tool: ToolKind, start: Point, cur: Point, shift: bool) Point {
        if (!shift) return cur;
        const dx = cur.x - start.x;
        const dy = cur.y - start.y;
        switch (tool) {
            .rect, .ellipse, .star, .lens => {
                const side: i32 = @intCast(@max(@abs(dx), @abs(dy)));
                return .{
                    .x = start.x + (if (dx >= 0) side else -side),
                    .y = start.y + (if (dy >= 0) side else -side),
                };
            },
            .line, .arrow => {
                const dxf: f32 = @floatFromInt(dx);
                const dyf: f32 = @floatFromInt(dy);
                const len = @sqrt(dxf * dxf + dyf * dyf);
                const angle = std.math.atan2(dyf, dxf);
                const step = std.math.pi / 4.0;
                const snapped = @round(angle / step) * step;
                return .{
                    .x = start.x + @as(i32, @intFromFloat(@round(@cos(snapped) * len))),
                    .y = start.y + @as(i32, @intFromFloat(@round(@sin(snapped) * len))),
                };
            },
            else => return cur,
        }
    }

    fn changed_annotation(self: *OverlaySession, before: Damage, a: *const annotation.Annotation, scale: f32) void {
        if (!self.dirty_canvas) {
            const after = Damage.of(a, scale, self.phase == .drawing_anno, self.canvas_area);
            self.damage = before.combine(after);
        } else self.damage = null;
        self.dirty_canvas = true;
    }

    // Keep image pixels, annotations and undo history in editor-local coordinates.
    fn move_pin(self: *OverlaySession, offset: Point) void {
        const move = self.platform.pin_move_editor orelse return;
        if (offset.x == self.pin_offset.x and offset.y == self.pin_offset.y) return;
        if (move(self.platform.context, offset.x, offset.y)) {
            self.cursor.x += self.pin_offset.x - offset.x;
            self.cursor.y += self.pin_offset.y - offset.y;
            self.pin_offset = offset;
        }
    }

    noinline fn pin_axis(target: i32, extent: i32, start: i32, end: i32, controls: i32) i32 {
        const limit = @max(0, extent - controls);
        return std.math.clamp(target, -@min(start, limit), @min(extent - end, limit));
    }

    noinline fn control_bounds(self: *const OverlaySession) Rect {
        const d = &self.displays.displays[@intCast(self.active_display)];
        const p = self.pin_offset;
        return .{
            .left = @max(0, -p.x),
            .top = @max(0, -p.y),
            .right = d.pixel_width - @max(0, p.x),
            .bottom = d.pixel_height - @max(0, p.y),
        };
    }

    fn handle_pointer_move(self: *OverlaySession, event: *const types.PointerEvent) void {
        const disp = &self.displays.displays[@intCast(self.active_display)];
        const shift = (event.modifiers & types.MOD_SHIFT) != 0;

        switch (self.phase) {
            .choosing => {
                self.dirty_magnifier = true;
                self.dirty_layers = true;
                // Keep the wheel's choice on this control, not its siblings.
                if (self.snap_manual and self.snap_count > 0 and !self.snap_rects[0].contains(self.cursor.x, self.cursor.y))
                    self.snap_manual = false;
                if (self.platform.snap_query_async) |query_fn| {
                    query_fn(self.platform.context, self.active_display, self.cursor, snap_trampoline, self);
                }
            },
            .dragging_select => {
                self.selection = Rect.from_corners(self.drag_anchor, self.cursor).intersect(.{
                    .left = 0,
                    .top = 0,
                    .right = disp.pixel_width,
                    .bottom = disp.pixel_height,
                });
                self.dirty_layers = true;
                self.dirty_magnifier = true;
                self.dirty_badge = true;
            },
            .moving_select => {
                const dx = self.cursor.x - self.drag_anchor.x;
                const dy = self.cursor.y - self.drag_anchor.y;
                if (self.pin_edit) {
                    const box = self.selection;
                    // Leave room for controls on the visible part of the window.
                    const bar = self.tb_layout.bar_rect;
                    return self.move_pin(.{
                        .x = pin_axis(self.pin_offset.x + dx, disp.pixel_width, box.left, box.right, bar.width()),
                        .y = pin_axis(self.pin_offset.y + dy, disp.pixel_height, box.top, box.bottom, bar.height() * 4),
                    });
                }
                const w = self.selection_before_drag.width();
                const h = self.selection_before_drag.height();
                const nx = @max(0, @min(self.selection_before_drag.left + dx, disp.pixel_width - w));
                const ny = @max(0, @min(self.selection_before_drag.top + dy, disp.pixel_height - h));
                self.selection = .{ .left = nx, .top = ny, .right = nx + w, .bottom = ny + h };
                self.dirty_layers = true;
            },
            .resizing_select => {
                const delta = self.rotation.inverse(.{ .x = self.cursor.x - self.drag_anchor.x, .y = self.cursor.y - self.drag_anchor.y });
                var r = resize_box(self.selection_before_drag, self.active_handle, delta.x, delta.y);
                if (self.rotation.radians != 0) {
                    const base = self.selection_before_drag;
                    const center = Point{ .x = @divTrunc(r.left + r.right, 2), .y = @divTrunc(r.top + r.bottom, 2) };
                    const rotated = self.rotation.map(base, center, false);
                    r.left += rotated.x - center.x;
                    r.right += rotated.x - center.x;
                    r.top += rotated.y - center.y;
                    r.bottom += rotated.y - center.y;
                }
                self.selection = r.intersect(.{ .left = 0, .top = 0, .right = disp.pixel_width, .bottom = disp.pixel_height });
                self.dirty_layers = true;
                self.dirty_badge = true;
            },
            .drawing_anno => {
                if (self.live_anno) |*anno| {
                    const before = Damage.of(anno, disp.scale_factor, true, self.canvas_area);
                    if (anno.tool == .pen or anno.tool == .marker) {
                        anno.append_point(self.allocator, self.cursor);
                    } else {
                        anno.end = constrain_end_point(anno.tool, anno.start, self.cursor, shift);
                    }
                    self.changed_annotation(before, anno, disp.scale_factor);
                }
            },
            .moving_anno => {
                if (self.picked_anno) |idx| {
                    if (idx < self.annotations.items.items.len) {
                        const a = &self.annotations.items.items[idx];
                        const before = Damage.of(a, disp.scale_factor, false, self.canvas_area);
                        const dx = self.cursor.x - self.drag_anchor.x;
                        const dy = self.cursor.y - self.drag_anchor.y;
                        if (self.resize_anno != .none and a.tool == .text) {
                            if (!self.scale_text(a, dx, dy)) return;
                        } else if (self.resize_anno != .none) {
                            const old = self.edit_snapshot orelse return;
                            const r = resize_box(Rect.from_corners(old.start, old.end), self.resize_anno, dx, dy);
                            a.start = .{ .x = r.left, .y = r.top };
                            a.end = .{ .x = r.right - 1, .y = r.bottom - 1 };
                        } else if (a.tool == .lens) {
                            const old = &(self.edit_snapshot orelse return);
                            a.drag_lens(old, self.selection, self.drag_anchor, self.cursor);
                        } else {
                            if (self.dragging_caption) {
                                a.move_caption(dx, dy);
                                a.caption_moved = true;
                            } else self.move_annotation(a, dx, dy);
                            self.drag_anchor = self.cursor;
                        }
                        self.changed_annotation(before, a, disp.scale_factor);
                    }
                }
            },
            .grabbing_endpoint => {
                if (self.picked_anno) |idx| {
                    if (idx < self.annotations.items.items.len) {
                        const a = &self.annotations.items.items[idx];
                        const before = Damage.of(a, disp.scale_factor, false, self.canvas_area);
                        if (self.grab_part == .start_point) {
                            a.start = constrain_end_point(a.tool, a.end, self.cursor, shift);
                        } else {
                            a.end = constrain_end_point(a.tool, a.start, self.cursor, shift);
                        }
                        self.changed_annotation(before, a, disp.scale_factor);
                    }
                }
            },
            .editing => {
                if (self.sampling_color) {
                    self.dirty_magnifier = true;
                    return;
                }
                if (!self.hover.rect.contains(event.x, event.y))
                    self.set_hover(self.tb_layout.hover_at(event.x, event.y), false);
            },
            .idle => {},
        }
    }

    const Target = union(enum) {
        blank,
        badge,
        typing,
        move,
        resize: ResizeHandle,
        draw,
        box: ResizeHandle,
        endpoint: annotation.GrabPart,
        item: usize,
    };

    fn over_bar(self: *const OverlaySession, p: Point) bool {
        return self.tb_layout.prop_rect.contains(p.x, p.y) or self.tb_layout.bar_rect.contains(p.x, p.y);
    }

    fn annotation_target(self: *const OverlaySession, p: Point, tool: ToolKind) ?Target {
        if (self.annotations.items.items.len == 0) return null;
        const disp = &self.displays.displays[@intCast(self.active_display)];
        const area = self.rotation.bounds(self.selection, .{ .right = disp.pixel_width, .bottom = disp.pixel_height });
        const i = self.annotations.pick(p.x, p.y, disp.scale_factor, area, tool, self.picked_anno) orelse return null;
        if (!self.alt_held and self.typing_text and self.active_tool == .text and i == self.picked_anno) return .typing;
        return .{ .item = i };
    }

    // Hover and press must agree, including when two handles overlap.
    fn canvas_target(self: *const OverlaySession, p: Point) Target {
        const disp = &self.displays.displays[@intCast(self.active_display)];
        const scale = disp.scale_factor;
        const radius = @as(u32, @intFromFloat(@round(7 * scale))) / 2 + @as(u32, @intFromFloat(@round(3 * scale)));
        const local = self.rotation.map(self.selection, p, true);
        const inside = self.selection.contains(local.x, local.y);
        // Alt grabs the visible object regardless of the selected drawing tool.
        if (inside and self.alt_held) {
            if (self.annotation_target(p, .none)) |hit| return hit;
        }
        if (self.picked_anno) |idx| {
            if (idx < self.annotations.items.items.len) {
                const picked = &self.annotations.items.items[idx];
                if (picked.handle_box(scale)) |box| {
                    const text = picked.tool == .text;
                    const h = hit_handle(box, p.x, p.y, if (text) radius else picked.grab_radius(radius), text);
                    if (h != .none) return if (self.alt_held and inside) .{ .item = idx } else .{ .box = h };
                }
                const part = picked.hit_endpoint(p.x, p.y, radius);
                if (part != .body) return if (self.alt_held and inside) .{ .item = idx } else .{ .endpoint = part };
            }
        }

        if (self.alt_held and inside) return if (self.pin_edit and (self.stitch_canvas.len != 0 or self.platform.pin_move_editor == null)) .blank else .move;
        if (!self.pin_edit) {
            const h = hit_handle(self.selection, local.x, local.y, radius, false);
            if (h != .none) return .{ .resize = h };
            // The selection border resizes regardless of the active tool, same
            // as its handles; a preselected remembered tool must not block it.
            const edge: u32 = @intFromFloat(@round(4 * scale));
            if (local.y >= self.selection.top and local.y < self.selection.bottom) {
                if (@abs(local.x - self.selection.left) <= edge) return .{ .resize = .left };
                if (@abs(local.x - self.selection.right) <= edge) return .{ .resize = .right };
            }
            if (local.x >= self.selection.left and local.x < self.selection.right) {
                if (@abs(local.y - self.selection.top) <= edge) return .{ .resize = .top };
                if (@abs(local.y - self.selection.bottom) <= edge) return .{ .resize = .bottom };
            }
            if (!inside) {
                const label = self.rotation.map(self.badge_rect, p, true);
                if (self.badge_rect.contains(label.x, label.y)) return .badge;
            }
        }

        if (!inside) return .blank;
        if (self.annotation_target(p, self.active_tool)) |hit| return hit;
        if (self.active_tool != .none) return .draw;
        if (self.pin_edit and (self.stitch_canvas.len != 0 or self.platform.pin_move_editor == null)) return .blank;
        return .move;
    }

    fn resize_cursor(h: ResizeHandle, radians: f32) types.Cursor {
        const axes = [_]types.Cursor{ .resize_we, .resize_nwse, .resize_ns, .resize_nesw };
        const step: i32 = @intFromFloat(@round(radians * (4.0 / std.math.pi)));
        return axes[@intCast(@mod(@as(i32, @backingInt(h)) + step, 4))];
    }

    pub fn cursor_at(self: *const OverlaySession, display: i32, p: Point) types.Cursor {
        if (self.phase == .idle or display < 0 or display >= self.displays.count) return .arrow;
        if (self.color_pick_only) return .picker;
        if (self.phase == .choosing) return .cross;
        if (display != self.active_display) return .arrow;
        if (self.sampling_color) return .picker;
        if (self.size_editor) |editor| {
            for (0..4) |i| {
                if (editor.item(i).contains(p.x, p.y)) return .text;
            }
            return .arrow;
        }
        if (self.bar_grab != null) return .move;
        if (self.sliding or self.pressed != .none or self.popup.count > 0) return .arrow;
        switch (self.phase) {
            .moving_select => return .move,
            .grabbing_endpoint => return .arrow,
            .moving_anno => return if (self.resize_anno == .none) .move else resize_cursor(self.resize_anno, 0),
            .resizing_select => return resize_cursor(self.active_handle, self.rotation.radians),
            .drawing_anno => return if (self.active_tool == .marker) .marker else .cross,
            .editing => {},
            else => return .cross,
        }
        if (self.over_bar(p)) return if (self.alt_held or self.tb_layout.background(p.x, p.y)) .move else .arrow;
        return switch (self.canvas_target(p)) {
            .move, .item => .move,
            .endpoint => .arrow,
            .box => |h| resize_cursor(h, 0),
            .resize => |h| resize_cursor(h, self.rotation.radians),
            .badge => .arrow,
            .typing => .text,
            .blank => switch (self.active_tool) {
                .none, .marker, .text => .arrow,
                else => .cross,
            },
            .draw => switch (self.active_tool) {
                .text => .text,
                .marker => .marker,
                else => .cross,
            },
        };
    }

    pub fn marker_width(self: *const OverlaySession) i32 {
        const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
        const marker = annotation.Annotation{ .tool = .marker, .color_rgb = 0, .size_index = self.size_index, .custom_size = self.custom_sizes[@backingInt(ToolKind.marker)] };
        const stroke = if (self.live_anno) |*a| a else &marker;
        return @max(1, @as(i32, @intFromFloat(@round(stroke.effective_stroke_px(scale)))));
    }

    // A native color dialog can close or replace the active editing session.
    fn choose_ink(self: *OverlaySession, initial: u32) ?u32 {
        const choose = self.platform.choose_color orelse return null;
        const picked = self.picked_anno;
        const session = self.stream.session;
        var color = initial;
        if (!choose(self.platform.context, &color) or self.phase != .editing or
            picked != self.picked_anno or session != self.stream.session) return null;
        return color;
    }

    // Handle pointer button press.
    fn handle_pointer_down(self: *OverlaySession, event: *const types.PointerEvent) void {
        self.set_hover(.{}, false);
        if (event.button == .right) {
            if (self.phase == .editing and !self.sampling_color) {
                if (self.tb_layout.hit_prop_action(event.x, event.y) == .text_outline) {
                    const initial = if (self.picked_anno) |i| self.annotations.items.items[i].stroke_color_rgb else self.cfg.text_outline_color;
                    const color = self.choose_ink(initial) orelse return;
                    if (self.picked_anno) |idx| {
                        const old = &self.annotations.items.items[idx];
                        if (old.stroke_color_rgb != color or old.text_style & annotation.TEXT_OUTLINE == 0) {
                            const a = self.edit_layer(idx) orelse return;
                            a.stroke_color_rgb = color;
                            a.text_style |= annotation.TEXT_OUTLINE;
                        }
                    }
                    self.cfg.text_outline_color = color;
                    self.text_style = self.current_prop_state().text_style | annotation.TEXT_OUTLINE;
                    if (self.cfg.remember_tools) self.cfg.text_style = self.text_style;
                    self.dirty_toolbar = true;
                    return;
                }
                if (self.tb_layout.hit_color(event.x, event.y)) |slot| {
                    self.cfg.palette[slot] = self.choose_ink(self.cfg.palette[slot]) orelse return;
                    self.apply_color_swatch(slot);
                    return;
                }
            }
            self.unwind_or_cancel(true);
            return;
        }
        if (event.button == .middle) {
            if (!self.sampling_color and (!self.is_editing_text() or self.empty_caption()) and self.accept_preview(true) and !self.selection.is_empty()) {
                self.finish_pin();
            }
            return;
        }
        if (event.button != .left) return;

        switch (self.phase) {
            .choosing => {
                self.drag_anchor = self.cursor;
                self.phase = .dragging_select;
            },
            .editing => {
                if (self.sampling_color) {
                    self.sample_color_into_swatch();
                    return;
                }
                self.alt_drag = self.alt_held;
                if (self.over_bar(self.cursor) and (self.alt_drag or self.tb_layout.background(event.x, event.y))) {
                    const bar = self.tb_layout.bar_rect;
                    self.drag_anchor = self.cursor;
                    self.bar_grab = .{ .offset = .{ .x = event.x - bar.left, .y = event.y - bar.top }, .before = self.bar_position };
                    self.dirty_toolbar = true;
                    return;
                }
                const btn = self.tb_layout.hit_button(event.x, event.y);
                if (btn != .none) {
                    if (!self.actions().enabled(btn)) return;
                    self.pressed = btn;
                    self.hover = self.tb_layout.hover_at(event.x, event.y);
                    self.dirty_toolbar = true;
                    return;
                }
                if (self.tb_layout.slider.contains(event.x, event.y)) {
                    if (!self.current_prop_state().slider_enabled()) return;
                    if (self.picked_anno) |idx| if (!self.capture_edit_snapshot(idx)) return;
                    self.sliding = true;
                    self.move_slider(event.x);
                    return;
                }
                if (self.tb_layout.hit_size(event.x, event.y)) |sz| {
                    self.apply_size_preset(sz);
                    return;
                }
                const prop_act = self.tb_layout.hit_prop_action(event.x, event.y);
                if (prop_act != .none) {
                    self.trigger_prop_action(prop_act);
                    return;
                }
                if (self.tb_layout.hit_color(event.x, event.y)) |col| {
                    self.apply_color_swatch(col);
                    return;
                }

                self.recent_brush = null;
                self.resize_anno = .none;
                self.dragging_caption = false;
                self.discard_draft();
                // Ctrl can grab any annotation without switching tools.
                const hit = if (!self.alt_drag and event.modifiers & types.MOD_CTRL != 0) blk: {
                    if (!self.contains_cursor()) return;
                    break :blk self.annotation_target(self.cursor, .none) orelse return;
                } else self.canvas_target(self.cursor);
                switch (hit) {
                    .badge => return self.open_size_editor(),
                    .typing => {
                        self.place_text_cursor(event.modifiers & types.MOD_SHIFT != 0);
                        self.text_cursor.dragging = true;
                        return;
                    },
                    .box, .endpoint => {
                        if (!self.capture_edit_snapshot(self.picked_anno orelse return)) return;
                        if (hit == .box) {
                            self.resize_anno = hit.box;
                            self.drag_anchor = self.cursor;
                            self.phase = .moving_anno;
                        } else {
                            self.grab_part = hit.endpoint;
                            self.phase = .grabbing_endpoint;
                        }
                        return;
                    },
                    .item => |idx| {
                        if (!self.alt_drag or self.picked_anno != idx) self.typing_text = false;
                        self.picked_anno = idx;
                        const picked = &self.annotations.items.items[idx];
                        self.dragging_caption = picked.tool == .number and picked.caption_box(self.displays.displays[@intCast(self.active_display)].scale_factor).contains(self.cursor.x, self.cursor.y);
                        self.groups.remember(picked.tool, picked.line_style, picked.uniform_arrow);
                        self.match_swatch(picked.color_rgb);
                        self.drag_anchor = self.cursor;
                        if (self.capture_edit_snapshot(idx)) self.phase = .moving_anno;
                        self.dirty_canvas = true;
                        self.dirty_toolbar = true;
                        self.dirty_layers = true;
                        return;
                    },
                    .draw => {
                        self.dirty_layers = true;
                        self.dirty_toolbar = true;
                        self.picked_anno = null;
                        self.start_live_annotation();
                        return;
                    },
                    .blank, .move, .resize => {},
                }
                if (self.picked_anno != null) {
                    self.picked_anno = null;
                    self.dirty_canvas = true;
                    self.dirty_toolbar = true;
                    self.dirty_layers = true;
                }
                if (hit == .blank) return;
                self.drag_anchor = self.cursor;
                self.selection_before_drag = self.selection;
                if (hit == .resize) {
                    self.active_handle = hit.resize;
                    self.phase = .resizing_select;
                    self.dirty_layers = true;
                    self.dirty_magnifier = true;
                    self.dirty_badge = true;
                } else {
                    if (self.pin_edit) self.pin_before_drag = self.pin_offset;
                    self.phase = .moving_select;
                }
            },
            else => {},
        }
    }

    // Handle pointer button release.
    fn handle_pointer_up(self: *OverlaySession, event: *const types.PointerEvent) void {
        if (event.button != .left) return;
        if (self.pressed != .none) {
            const pressed = self.pressed;
            self.clear_pressed();
            if (self.tb_layout.hit_button(event.x, event.y) == pressed) self.trigger_toolbar_button(pressed);
            return;
        }

        // The final move may have been coalesced by the native message queue.
        if (self.phase != .editing and self.phase != .choosing and (event.x != self.original_cursor.x or event.y != self.original_cursor.y)) self.handle_pointer_move(event);
        self.finish_drag(true);
    }

    fn finish_drag(self: *OverlaySession, released: bool) void {
        switch (self.phase) {
            .dragging_select => {
                const moved = @abs(self.cursor.x - self.drag_anchor.x) > 3 or @abs(self.cursor.y - self.drag_anchor.y) > 3;
                if (released and !moved) self.selection = self.snap_at(self.drag_anchor);
                if (!released or !selectable(self.selection)) {
                    self.phase = .choosing;
                    self.selection = .{};
                    self.snap_count = 0;
                    self.snap_manual = false;
                    if (released) {
                        if (self.platform.snap_query_async) |query| query(self.platform.context, self.active_display, self.cursor, snap_trampoline, self);
                    } else self.dirty_badge = true;
                    self.dirty_layers = true;
                } else self.accept_selection(false);
            },
            .moving_select, .resizing_select => {
                // Opposite handles can coincide for a frame while crossing.
                // Never leave the editor without a usable selection on release.
                if (self.phase == .resizing_select and !selectable(self.selection)) self.selection = self.selection_before_drag;
                self.phase = .editing;
                self.emit(.selection, 0);
                self.dirty_layers = true;
                self.dirty_badge = true;
            },
            .drawing_anno => {
                self.phase = .editing;
                self.damage = null;
                self.dirty_layers = true;
                self.dirty_canvas = true;
                self.dirty_toolbar = true;
                if (self.live_anno) |anno| {
                    // Ignore a click before it creates a handle or clears redo.
                    // A single brush point is still a valid mark.
                    const brush = anno.tool == .pen or anno.tool == .marker;
                    if (!brush) {
                        const dx = @abs(anno.end.x - anno.start.x);
                        const dy = @abs(anno.end.y - anno.start.y);
                        const segment = anno.tool == .line or anno.tool == .arrow;
                        if (if (segment) dx + dy < 3 else @min(dx, dy) < 2) return self.clear_live_anno();
                    }
                    self.annotations.push(self.allocator, anno) catch return self.clear_live_anno();
                    self.live_anno = null;
                    const idx = self.annotations.items.items.len - 1;
                    if (brush) self.recent_brush = idx else self.picked_anno = idx;
                }
            },
            .moving_anno, .grabbing_endpoint => {
                self.phase = .editing;
                self.dirty_toolbar = true;
                const before = self.edit_snapshot orelse return;
                const idx = self.picked_anno orelse return self.clear_edit_snapshot();
                if (idx >= self.annotations.items.items.len) return self.clear_edit_snapshot();
                const a = &self.annotations.items.items[idx];
                if (self.typing_text) self.dirty_canvas = true;
                if (before.custom_size == a.custom_size and std.meta.eql(before.start, a.start) and std.meta.eql(before.end, a.end) and
                    std.meta.eql(before.lens_at, a.lens_at) and std.meta.eql(before.number_at, a.number_at))
                {
                    self.clear_edit_snapshot();
                    a.caption_moved = before.caption_moved;
                    if (released and !self.alt_drag and self.resize_anno == .none and a.has_text() and (self.active_tool == a.tool or self.dragging_caption)) self.begin_typing(idx);
                } else self.commit_edit_snapshot();
            },
            else => {},
        }
    }

    fn contains_cursor(self: *const OverlaySession) bool {
        const p = self.rotation.map(self.selection, self.cursor, true);
        return self.selection.contains(p.x, p.y);
    }

    fn move_annotation(self: *const OverlaySession, a: *annotation.Annotation, dx: i32, dy: i32) void {
        a.translate(dx, dy);
        self.place_caption(a);
    }

    fn end_number(self: *OverlaySession, accept: bool) void {
        const edit = self.number_editor orelse return;
        self.number_editor = null;
        const idx = self.picked_anno orelse return;
        const a = &self.annotations.items.items[idx];
        const value = a.number_value;
        a.number_value = edit.original;
        self.place_caption(a);
        self.dirty_canvas = true;
        if (!accept or value == edit.original or !self.capture_edit_snapshot(idx)) return;
        a.number_value = value;
        self.place_caption(a);
        self.commit_edit_snapshot();
        self.dirty_toolbar = true;
    }

    fn handle_double_click(self: *OverlaySession) void {
        if (self.phase != .editing or self.over_bar(self.cursor) or !self.contains_cursor()) return;
        switch (self.canvas_target(self.cursor)) {
            .item => |idx| {
                const a = &self.annotations.items.items[idx];
                const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
                if (a.tool == .number and a.number_box(scale).inflate(2).contains(self.cursor.x, self.cursor.y)) {
                    self.picked_anno = idx;
                    self.typing_text = false;
                    self.match_swatch(a.color_rgb);
                    self.number_editor = .{ .original = a.number_value };
                    self.dirty_canvas = true;
                    self.dirty_toolbar = true;
                } else if (a.has_text()) self.begin_typing(idx);
            },
            .blank, .draw, .move => if (self.cfg.auto_copy_on_double_click and (!self.is_editing_text() or self.empty_caption())) self.confirm_image(),
            else => {},
        }
    }

    // Step through nested snapped UI elements or fine-tune annotation size / lens zoom on scroll.
    fn handle_wheel(self: *OverlaySession, event: *const types.PointerEvent) void {
        if (self.phase == .choosing and self.snap_count > 1) {
            self.snap_manual = true;
            if (event.wheel_delta_y > 0.0) {
                self.snap_index = @min(self.snap_index + 1, self.snap_count - 1);
            } else if (event.wheel_delta_y < 0.0 and self.snap_index > 0) {
                self.snap_index -= 1;
            }
            self.selection = self.snap_rects[self.snap_index];
            self.dirty_layers = true;
            self.dirty_badge = true;
        } else if (self.phase == .editing) {
            const step: i32 = if (event.wheel_delta_y > 0.0) 1 else if (event.wheel_delta_y < 0.0) -1 else 0;
            if (step == 0) return;

            self.step_size(step);
        }
    }

    // Project onto the original diagonal, never the last measured glyphs.
    // Hinting rounds each line independently, so anchor after measuring.
    fn scale_text(self: *OverlaySession, a: *annotation.Annotation, dx: i32, dy: i32) bool {
        const old = &(self.edit_snapshot orelse return false);
        const left = self.resize_anno == .top_left or self.resize_anno == .bottom_left;
        const top = self.resize_anno == .top_left or self.resize_anno == .top_right;
        const w: f32 = @floatFromInt(old.end.x - old.start.x);
        const h: f32 = @floatFromInt(old.end.y - old.start.y);
        const x: f32 = @floatFromInt(if (left) -dx else dx);
        const y: f32 = @floatFromInt(if (top) -dy else dy);
        const size = old.effective_stroke_px(1);
        const range = self.current_prop_state().size_range();
        const next = @round(size * (1 + (x * w + y * h) / (w * w + h * h)));
        const custom = if (next == size) old.custom_size else std.math.clamp(@as(i32, @intFromFloat(next)), range[0], range[1]);
        if (a.custom_size == custom) return false;
        a.custom_size = custom;
        a.start = old.start;
        self.measure_text(a);
        if (left or top) a.translate(if (left) old.end.x - a.end.x else 0, if (top) old.end.y - a.end.y else 0);
        self.dirty_toolbar = true;
        return true;
    }

    fn step_size(self: *OverlaySession, step: i32) void {
        const state = self.current_prop_state();
        if (state.tool == .none or state.tool == .spot) return;
        self.adjust_size(state, state.size_value() + step * (if (state.tool == .lens) @as(i32, 100) else 1));
    }

    fn adjust_size(self: *OverlaySession, state: toolbar.PropBarState, value: i32) void {
        const limits = state.size_range();
        const size = std.math.clamp(value, limits[0], limits[1]);
        if (size == state.size_value()) return;
        if (self.picked_anno) |idx| if (!self.capture_edit_snapshot(idx)) return;
        self.set_size(state.tool, size);
        if (self.tooltip_visible and self.hover.item == .slider) self.dirty_tooltip = true;
        self.commit_edit_snapshot();
    }

    fn set_size(self: *OverlaySession, tool: ToolKind, size: i32) void {
        if (tool == .lens) self.lens_zoom_milli = size else self.custom_sizes[@backingInt(tool)] = size;
        if (self.cfg.remember_tools and tool != .lens) self.cfg.last_custom_size = size;
        if (self.picked_anno) |i| {
            const a = &self.annotations.items.items[i];
            if (a.tool == .lens) a.lens_zoom_milli = size else a.custom_size = size;
            self.measure_text(a);
            self.dirty_canvas = true;
        }
        self.dirty_toolbar = true;
    }

    fn move_slider(self: *OverlaySession, x: i32) void {
        const state = self.current_prop_state();
        const range = state.size_range();
        const track = toolbar.slider_track(self.tb_layout.slider, state.tool == .lens);
        const distance = @max(1, track[1] - track[0]);
        const offset = std.math.clamp(x - track[0], 0, distance);
        self.set_size(state.tool, range[0] + @as(i32, @intCast(@divTrunc(@as(i64, offset) * (range[1] - range[0]) + @divTrunc(distance, 2), distance))));
    }

    fn end_slider(self: *OverlaySession) void {
        self.sliding = false;
        self.commit_edit_snapshot();
        self.dirty_toolbar = true;
    }

    fn step_popup(self: *OverlaySession, next: bool) void {
        const p = &self.popup;
        const i = p.hover orelse p.selected;
        p.hover = if (next) (i + 1) % p.count else if (i == 0) p.count - 1 else i - 1;
        p.reveal(p.hover.?);
    }

    fn discard_draft(self: *OverlaySession) void {
        if (!self.annotations.discard_empty(self.allocator, self.picked_anno)) return;
        self.picked_anno = null;
        self.typing_text = false;
        self.dirty_canvas = true;
        self.dirty_toolbar = true;
    }

    // Keep the active icon, selected annotation and persistent defaults in sync.
    fn select_tool(self: *OverlaySession, tool: ToolKind) void {
        self.recent_brush = null;
        self.discard_draft();
        if (tool != .none) self.remember(tool);
        if (self.picked_anno != null) self.dirty_canvas = true;
        self.active_tool = tool;
        self.emit(.tool, @backingInt(tool));
        self.picked_anno = null;
        self.typing_text = false;
        self.dirty_toolbar = true;
        self.dirty_layers = true;
    }

    fn remember(self: *OverlaySession, tool: ToolKind) void {
        self.groups.remember(tool, self.line_style, self.cfg.uniform_arrow);
        if (self.cfg.remember_tools) {
            self.cfg.shape_tool = @backingInt(self.groups.shape);
            self.cfg.brush_tool = @backingInt(self.groups.brush);
            self.cfg.stroke_choice = self.groups.stroke;
            self.cfg.last_tool = @backingInt(tool);
        }
    }

    fn choose_popup(self: *OverlaySession, row: u16) void {
        if (self.popup.families.len != 0) {
            if (row == self.popup.selected) return;
            const family = if (row == 0) null else self.popup.families[row].ptr;
            if (self.picked_anno) |idx| {
                const a = self.edit_layer(idx) orelse return;
                a.family = family;
                self.measure_text(a);
            }
            self.family = family;
            self.dirty_toolbar = true;
            return;
        }
        const index: u8 = @intCast(row);
        const command = self.popup.commands[index];
        if (command != .none) {
            self.popup = .{};
            self.trigger_toolbar_button(command);
            return;
        }
        const state = self.current_prop_state();
        const opacity = self.popup.opacity;
        const tool = if (opacity) state.tool else state.variant_tool(index);
        if (opacity) self.marker_alpha = @intCast(@divTrunc((@as(u16, index) + 1) * 255 + 5, 10));
        if (tool == .line or tool == .arrow) {
            self.line_style = @fromBackingInt(@intCast(index % 3));
            if (tool == .arrow) self.cfg.uniform_arrow = index >= 6;
        }
        const target = self.picked_anno orelse self.recent_brush;
        if (target) |idx| {
            if (idx < self.annotations.items.items.len) {
                const a = &self.annotations.items.items[idx];
                if ((self.picked_anno != null or ((a.tool == .pen or a.tool == .marker) and (tool == .pen or tool == .marker))) and
                    (a.tool != tool or (opacity and a.alpha != self.marker_alpha) or (state.variant() != index and state.variant_count() == 9)))
                {
                    _ = self.edit_layer(idx) orelse return;
                    a.tool = tool;
                    a.line_style = self.line_style;
                    a.uniform_arrow = self.cfg.uniform_arrow;
                    a.alpha = if (tool == .marker) self.marker_alpha else 255;
                }
            }
        }
        self.active_tool = tool;
        self.emit(.tool, @backingInt(tool));
        self.remember(tool);
        self.dirty_toolbar = true;
        self.dirty_layers = true;
    }

    // Save one undo step before an immediate property or position change.
    // Renumbering and gestures commit afterwards, once the result is known.
    fn edit_layer(self: *OverlaySession, idx: usize) ?*annotation.Annotation {
        if (idx >= self.annotations.items.items.len) return null;
        const a = &self.annotations.items.items[idx];
        const before = a.clone(self.allocator) catch return null;
        if (self.annotations.can_redo() or !self.annotations.can_undo()) self.dirty_toolbar = true;
        self.annotations.record_edit(self.allocator, idx, before) catch return null;
        self.dirty_canvas = true;
        return a;
    }

    // Apply size preset to picked annotation (with undo) or default tool state.
    fn apply_size_preset(self: *OverlaySession, sz: u8) void {
        const state = self.current_prop_state();
        self.custom_sizes[@backingInt(state.tool)] = 0;
        self.size_index = sz;
        if (self.cfg.remember_tools) self.cfg.last_size = sz;
        self.dirty_toolbar = true;
        if (self.picked_anno) |idx| {
            if (state.size_index == sz and state.custom_size == 0) return;
            const a = self.edit_layer(idx) orelse return;
            a.size_index = sz;
            a.custom_size = 0;
            self.measure_text(a);
        }
    }

    // The active color: a palette slot, or the custom color chosen via the dialog.
    fn current_color(self: *const OverlaySession) u32 {
        return if (self.color_index >= types.PALETTE_SIZE) self.custom_color else self.cfg.palette[self.color_index];
    }

    fn match_swatch(self: *OverlaySession, color: u32) void {
        if (self.color_index < types.PALETTE_SIZE and self.cfg.palette[self.color_index] == color) return;
        for (self.cfg.palette, 0..) |rgb, i| {
            if (rgb == color) {
                self.color_index = @intCast(i);
                return;
            }
        }
    }

    // Apply palette swatch color to picked annotation (with undo) or default tool state.
    fn apply_color_swatch(self: *OverlaySession, col_idx: u8) void {
        self.color_index = col_idx;
        self.dirty_toolbar = true;
        if (self.picked_anno) |idx| {
            const rgb = self.cfg.palette[col_idx];
            if (self.annotations.items.items[idx].color_rgb == rgb) return;
            const a = self.edit_layer(idx) orelse return;
            a.color_rgb = rgb;
        }
    }

    // Keep names stable across edits and undo. Captures that never open
    // the font list pay no enumeration or allocation cost.
    fn add_family(ctx: ?*anyopaque, name: [*:0]const u8) callconv(.c) void {
        const self: *OverlaySession = @ptrCast(@alignCast(ctx.?));
        const names = self.families.items;
        const str = std.mem.span(name);
        if (str.len == 0 or names.len == std.math.maxInt(u16)) return;
        var at: usize = @min(1, names.len);
        var end = names.len;
        while (at < end) {
            const mid = (at + end) / 2;
            switch (std.ascii.orderIgnoreCase(str, names[mid])) {
                .lt => end = mid,
                .eq => return,
                .gt => at = mid + 1,
            }
        }
        const copy = self.allocator.dupeSentinel(u8, str, 0) catch return;
        self.families.insert(self.allocator, at, copy) catch self.allocator.free(copy);
    }

    fn font_popup(self: *OverlaySession) void {
        const list = self.platform.list_fonts orelse return;
        if (self.families.items.len == 0) {
            add_family(self, @import("i18n.zig").native(self.cfg.active_language(), "System default"));
            if (self.families.items.len == 0) return;
            list(add_family, self);
        }
        const current = self.current_prop_state().family;
        const names = self.families.items;
        var menu = toolbar.Popup{ .families = names, .count = @intCast(names.len) };
        for (names, 0..) |name, i| {
            if (name.ptr == current) menu.selected = @intCast(i);
        }
        const bar = &self.tb_layout;
        self.popup = bar.place_popup(self.control_bounds(), self.selection, bar.action_rect(.select_font).left, bar.button * 10, menu);
        self.dirty_popup = true;
    }

    // The wide selector edits the current object and also sets the next tool.
    fn trigger_prop_action(self: *OverlaySession, act: toolbar.PropActionId) void {
        const state = self.current_prop_state();
        if (state.disabled(act)) return;
        self.emit(.property, @backingInt(act));
        self.dirty_toolbar = true;
        switch (act) {
            .select_font => return self.font_popup(),
            .caption_tail => self.caption_tail = !state.caption_tail,
            .caption_frame => {
                if (state.tool == .number) self.caption_frame = !state.caption_frame else self.text_background = !state.caption_frame;
            },
            .variants, .opacity => {
                self.popup = self.tb_layout.popup(self.control_bounds(), self.selection, state, act == .opacity);
                self.dirty_popup = true;
                return;
            },
            .bring_front, .send_back => {
                if (self.picked_anno) |idx| {
                    self.picked_anno = self.annotations.reorder(self.allocator, idx, act == .bring_front) catch return;
                    self.dirty_canvas = true;
                }
                return;
            },
            .custom_color => {
                const initial = if (self.picked_anno) |idx| self.annotations.items.items[idx].color_rgb else self.custom_color;
                const color = self.choose_ink(initial) orelse return;
                self.custom_color = color;
                self.color_index = types.PALETTE_SIZE;
                if (self.picked_anno) |idx| {
                    if (self.annotations.items.items[idx].color_rgb == color) return;
                    const a = self.edit_layer(idx) orelse return;
                    a.color_rgb = color;
                    self.dirty_canvas = true;
                }
                self.dirty_layers = true;
            },
            .text_bold, .text_italic, .text_shadow, .text_outline => {
                const flag: u8 = switch (act) {
                    .text_bold => annotation.TEXT_BOLD,
                    .text_italic => annotation.TEXT_ITALIC,
                    .text_outline => annotation.TEXT_OUTLINE,
                    else => annotation.TEXT_SHADOW,
                };
                self.text_style = state.text_style ^ flag;
                if (self.cfg.remember_tools) self.cfg.text_style = self.text_style;
            },
            .outline, .solid, .bordered => {
                const bordered = state.fill_style == .bordered;
                const picked = if (self.picked_anno) |i| &self.annotations.items.items[i] else null;
                if (act == .bordered) {
                    const initial = if (picked) |a|
                        (if (bordered) a.stroke_color_rgb else a.color_rgb)
                    else if (bordered) self.stroke_color else self.current_color();
                    self.stroke_color = if (self.platform.choose_color == null) initial else self.choose_ink(initial) orelse return;
                }
                self.fill_style = switch (act) {
                    .outline => .outline,
                    .solid => .solid,
                    else => .bordered,
                };
                if (self.picked_anno) |idx| {
                    if (self.fill_style == state.fill_style and (!bordered or self.stroke_color == self.annotations.items.items[idx].stroke_color_rgb)) return;
                }
            },
            .random_mosaic => self.random_mosaic = !state.random_mosaic,
            .none => return,
        }
        if (self.picked_anno) |idx| {
            const a = self.edit_layer(idx) orelse return;
            switch (act) {
                .caption_frame => a.caption_frame = !state.caption_frame,
                .caption_tail => a.caption_tail = self.caption_tail,
                .outline, .solid, .bordered => {
                    a.fill_style = self.fill_style;
                    if (self.fill_style == .bordered) a.stroke_color_rgb = self.stroke_color;
                },
                .text_bold, .text_italic, .text_shadow, .text_outline => {
                    a.text_style = self.text_style;
                    self.measure_text(a);
                },
                .random_mosaic => {
                    self.mosaic_seed_counter +%= 1;
                    a.mosaic_seed = if (self.random_mosaic) @max(self.mosaic_seed_counter, 1) else 0;
                },
                else => unreachable,
            }
        }
    }

    // Sample pixel color from frozen screenshot directly into active palette slot.
    fn sample_color_into_swatch(self: *OverlaySession) void {
        if (self.color_index >= types.PALETTE_SIZE) return;
        self.sampling_color = false;
        const disp = self.ensure_cpu_pixels() orelse return;
        const cx = @max(0, @min(self.cursor.x, disp.pixel_width - 1));
        const cy = @max(0, @min(self.cursor.y, disp.pixel_height - 1));
        const px = disp.pixels_bgra.?[@as(usize, @intCast(cy)) * @as(usize, @intCast(disp.stride_pixels)) + @as(usize, @intCast(cx))];
        self.cfg.palette[self.color_index] = px & 0x00FFFFFF;
        self.apply_color_swatch(self.color_index);
        self.dirty_layers = true;
    }

    fn place_text_cursor(self: *OverlaySession, extend: bool) void {
        const a = &self.annotations.items.items[self.picked_anno.?];
        const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
        self.text_cursor.move(TextCursor.hit(a, self.platform, scale, self.cursor.x, self.cursor.y), extend);
        self.dirty_canvas = true;
    }

    // Measure at the active insertion point, including after restyling.
    pub fn text_caret(self: *const OverlaySession, display: i32) ?Rect {
        if (display != self.active_display or self.phase != .editing or self.size_editor != null or
            self.bar_grab != null or self.popup.count != 0 or self.sampling_color or !self.is_editing_text()) return null;
        return self.caret_rect(self.picked_anno.?);
    }

    fn caret_rect(self: *const OverlaySession, idx: usize) Rect {
        const a = &self.annotations.items.items[idx];
        const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
        const x = a.text_x(self.platform, scale, self.text_cursor.offset);
        const y = a.line_y(scale, self.text_cursor.offset);
        return .{ .left = x, .top = y, .right = x + 2, .bottom = y + a.row_height(scale) };
    }

    fn begin_typing(self: *OverlaySession, idx: usize) void {
        self.picked_anno = idx;
        self.typing_text = true;
        self.active_tool = self.annotations.items.items[idx].tool;
        self.match_swatch(self.annotations.items.items[idx].color_rgb);
        self.text_cursor = .{};
        self.place_text_cursor(false);
        self.dirty_toolbar = true;
        self.dirty_layers = true;
    }

    // Begin drawing a new annotation of the active tool type.
    fn start_live_annotation(self: *OverlaySession) void {
        self.clear_live_anno();
        var seed: u32 = 0;
        if (self.active_tool == .mosaic and self.random_mosaic) {
            self.mosaic_seed_counter +%= 1;
            if (self.mosaic_seed_counter == 0) self.mosaic_seed_counter = 1;
            seed = self.mosaic_seed_counter;
        }

        var anno = annotation.Annotation{
            .tool = self.active_tool,
            .color_rgb = self.current_color(),
            .stroke_color_rgb = if (self.active_tool == .text) self.cfg.text_outline_color else self.stroke_color,
            .custom_size = self.custom_sizes[@backingInt(self.active_tool)],
            .size_index = self.size_index,
            .alpha = if (self.active_tool == .marker) self.marker_alpha else 255,
            .fill_style = self.fill_style,
            .line_style = self.line_style,
            .uniform_arrow = self.cfg.uniform_arrow,
            .text_style = if (self.active_tool == .number) annotation.TEXT_SHADOW else self.text_style,
            .caption_frame = if (self.active_tool == .number) self.caption_frame else self.text_background,
            .caption_tail = self.caption_tail,
            .family = self.family,
            .lens_zoom_milli = self.lens_zoom_milli,
            .mosaic_seed = seed,
            .start = self.cursor,
            .end = self.cursor,
        };

        if (self.active_tool == .number) {
            anno.number_at = self.cursor;
            anno.number_value = self.annotations.next_number;
            self.measure_text(&anno);
            self.annotations.push(self.allocator, anno) catch return;
            self.begin_typing(self.annotations.items.items.len - 1);
            self.dirty_canvas = true;
            return;
        }

        if (self.active_tool == .text) {
            // Anchor the line at the center of the I-beam.
            const scale = self.displays.displays[@intCast(self.active_display)].scale_factor;
            const half: i32 = @intFromFloat(@round(anno.effective_stroke_px(scale) * 0.625));
            anno.start.y -= half;
            anno.end = anno.start;
            self.measure_text(&anno);
            self.annotations.begin_text(self.allocator, anno) catch return;
            self.begin_typing(self.annotations.items.items.len - 1);
            return;
        }

        if (self.active_tool == .pen or self.active_tool == .marker) {
            anno.append_point(self.allocator, self.cursor);
        }

        self.live_anno = anno;
        self.phase = .drawing_anno;
        self.dirty_canvas = true;
    }

    // Execute an action triggered by clicking a toolbar button.
    pub fn trigger_toolbar_button(self: *OverlaySession, btn: toolbar.ToolbarButtonId) void {
        if (self.phase != .editing or self.sliding or self.number_editor != null) return;
        self.set_hover(.{}, false);
        self.recent_brush = null;
        if (toolbar.button_to_tool(btn)) |tool| {
            return self.select_tool(if (self.active_tool == tool) .none else tool);
        }
        switch (btn) {
            .action_undo, .action_redo => {
                if (btn == .action_undo and !self.annotations.can_undo()) return;
                if (btn == .action_redo and !self.annotations.can_redo()) return;
                self.discard_draft();
                const changed = if (btn == .action_undo) self.annotations.undo(self.allocator) else self.annotations.redo(self.allocator);
                if (changed) {
                    self.picked_anno = null;
                    self.typing_text = false;
                    self.dirty_canvas = true;
                    self.dirty_toolbar = true;
                    self.dirty_layers = true;
                }
            },
            .action_pin => self.finish_pin(),
            .action_save => {
                if (self.cfg.save_quiet) _ = self.finish_quick_save() else self.finish_save();
            },
            .action_ocr => self.finish_ocr(false),
            .action_ocr_copy => self.finish_ocr(true),
            .action_rec => self.finish_record(self.cfg.rec_format == .gif),
            .action_long => self.finish_long_capture(),
            .action_close => self.leave(.close),
            .action_ok => self.confirm_image(),
            else => {},
        }
    }

    // Ctrl grows the near edge. Ctrl+Shift pulls the opposite edge inward.
    fn nudge_active(self: *OverlaySession, dx: i32, dy: i32, ctrl: bool, shift: bool) void {
        if (self.phase == .choosing or self.phase == .dragging_select) {
            if (self.platform.nudge_cursor) |move| move(self.platform.context, self.active_display, dx, dy);
            return;
        }
        if (self.phase != .editing) return;
        if (self.picked_anno) |idx| {
            const a = self.edit_layer(idx) orelse return;
            self.move_annotation(a, dx, dy);
            return;
        }
        if (self.pin_edit) return;
        const disp = &self.displays.displays[@intCast(self.active_display)];
        var r = self.selection;
        if (ctrl) {
            if ((dx < 0) != shift) r.left += dx else r.right += dx;
            if ((dy < 0) != shift) r.top += dy else r.bottom += dy;
            if (r.is_empty()) return;
            if (self.rotation.radians == 0) {
                r = r.intersect(.{ .right = disp.pixel_width, .bottom = disp.pixel_height });
            } else {
                if (r.width() > disp.pixel_width or r.height() > disp.pixel_height) return;
                // Each step moves the center half a pixel in the local axes.
                // Carry the subpixel part through repeats to avoid drift.
                const rot = self.rotation;
                const x: f32 = @floatFromInt(dx);
                const y: f32 = @floatFromInt(dy);
                self.resize_fraction[0] += ((rot.c - 1) * x - rot.s * y) * 0.5;
                self.resize_fraction[1] += (rot.s * x + (rot.c - 1) * y) * 0.5;
                const sx = @floor(self.resize_fraction[0] + 0.5);
                const sy = @floor(self.resize_fraction[1] + 0.5);
                self.resize_fraction[0] -= sx;
                self.resize_fraction[1] -= sy;
                r.left += @intFromFloat(sx);
                r.right += @intFromFloat(sx);
                r.top += @intFromFloat(sy);
                r.bottom += @intFromFloat(sy);
            }
        }
        const w = r.width();
        const h = r.height();
        const nx = std.math.clamp(r.left + if (ctrl) 0 else dx, 0, disp.pixel_width - w);
        const ny = std.math.clamp(r.top + if (ctrl) 0 else dy, 0, disp.pixel_height - h);
        const next = Rect{ .left = nx, .top = ny, .right = nx + w, .bottom = ny + h };
        if (next.equals(self.selection) or next.is_empty()) return;
        self.selection = next;
        self.emit(.selection, 0);
        self.dirty_badge = true;
        self.dirty_layers = true;
    }

    fn resize_box(initial: Rect, handle: ResizeHandle, dx: i32, dy: i32) Rect {
        var r = initial;
        switch (handle) {
            .top_left => {
                r.left += dx;
                r.top += dy;
            },
            .top => r.top += dy,
            .top_right => {
                r.right += dx;
                r.top += dy;
            },
            .right => r.right += dx,
            .bottom_right => {
                r.right += dx;
                r.bottom += dy;
            },
            .bottom => r.bottom += dy,
            .bottom_left => {
                r.left += dx;
                r.bottom += dy;
            },
            .left => r.left += dx,
            .none => {},
        }
        if (r.left > r.right) std.mem.swap(i32, &r.left, &r.right);
        if (r.top > r.bottom) std.mem.swap(i32, &r.top, &r.bottom);
        return r;
    }

    fn hit_handle(r: Rect, x: i32, y: i32, hit: u32, corners_only: bool) ResizeHandle {
        const mx = @divTrunc(r.left + r.right, 2);
        const my = @divTrunc(r.top + r.bottom, 2);

        const near_l = @abs(x - r.left) <= hit;
        const near_r = @abs(x - r.right) <= hit;
        const near_t = @abs(y - r.top) <= hit;
        const near_b = @abs(y - r.bottom) <= hit;
        const near_mx = @abs(x - mx) <= hit;
        const near_my = @abs(y - my) <= hit;

        if (near_l and near_t) return .top_left;
        if (near_r and near_t) return .top_right;
        if (near_l and near_b) return .bottom_left;
        if (near_r and near_b) return .bottom_right;
        if (corners_only) return .none;
        if (near_mx and near_t) return .top;
        if (near_mx and near_b) return .bottom;
        if (near_l and near_my) return .left;
        if (near_r and near_my) return .right;
        return .none;
    }

    // Ensure CPU-readable background pixels are available on the active display.
    fn ensure_cpu_pixels(self: *OverlaySession) ?*types.Display {
        const disp = &self.displays.displays[@intCast(self.active_display)];
        if (disp.pixels_bgra == null) {
            if (self.platform.capture_map_cpu) |map_fn| {
                _ = map_fn(self.platform.context, self.active_display, disp);
            }
        }
        if (disp.pixel_width <= 0 or disp.pixel_height <= 0 or disp.stride_pixels < disp.pixel_width) return null;
        return if (disp.pixels_bgra != null) disp else null;
    }

    fn scene(self: *const OverlaySession) capture_image.Scene {
        return .{
            .allocator = self.allocator,
            .platform = self.platform,
            .annotations = &self.annotations,
            .selection = self.selection,
            .rotation = self.rotation,
        };
    }

    pub fn build_output_image(self: *OverlaySession) ?capture_image.Image {
        if (self.pin_edit) {
            if (self.displays.pin_pixels) |pixels| {
                return self.scene().pin(pixels, self.displays.pin_size, self.displays.displays[0].scale_factor);
            }
        }
        return self.compose(false, null);
    }

    // A zoomed pin or a long page is only scaled for display.
    fn badge_size(self: *const OverlaySession) types.Size {
        if (self.pin_edit and self.displays.pin_pixels != null) return self.displays.pin_size;
        return .{ .width = self.selection.width(), .height = self.selection.height() };
    }

    pub fn compose(self: *OverlaySession, transparent: bool, target: ?[]u32) ?capture_image.Image {
        const image = self.scene();
        if (!transparent and !self.pin_edit) {
            const disp = &self.displays.displays[@intCast(self.active_display)];
            if (image.read_region(self.active_display, disp, target)) |result| return result;
        }
        return image.render(self.ensure_cpu_pixels() orelse return null, transparent, target);
    }

    const Destination = enum(i32) { automatic, dialog, clipboard };

    fn confirm_image(self: *OverlaySession) void {
        if (self.pin_edit and self.stitch_canvas.len == 0) self.finish_pin() else self.finish_copy(.interactive);
    }

    fn finish_copy(self: *OverlaySession, mode: enum { direct, interactive }) void {
        const scrolling = self.stitch_canvas.len != 0 and self.scroll_reply != null;
        if (!scrolling and self.sink == null) {
            _ = self.output(.clipboard);
            return;
        }
        const session = self.stream.session;
        const img = self.build_output_image() orelse return;
        defer self.allocator.free(img.pixels);
        if (scrolling) {
            if (!self.send_scroll(img.pixels, img.width, img.height)) return;
        } else {
            const idx = self.active_display;
            const disp = &self.displays.displays[@intCast(idx)];
            const png = if (self.cfg.hdr_output and disp.hdr_rgba16f != null) self.encode_hdr(disp) catch return else null;
            defer if (png) |data| self.allocator.free(data);
            const notify = self.sink.?;
            self.sink = null;
            const accepted = notify(self.sink_ctx, idx, self.selection, img.pixels.ptr, if (png) |data| data.ptr else null, if (png) |data| data.len else 0, .copy, false);
            if (!self.is_active() or session != self.stream.session) return;
            // A direct request has no editor in which the caller could retry.
            if (!accepted and mode == .interactive) {
                self.sink = notify;
                return;
            }
            self.sink_ctx = null;
        }
        if (self.is_active() and session == self.stream.session) self.end_output(.clipboard);
    }

    pub fn finish_quick_save(self: *OverlaySession) bool {
        return self.output(.automatic);
    }

    pub fn finish_save(self: *OverlaySession) void {
        _ = self.output(.dialog);
    }

    fn encode_hdr(self: *OverlaySession, disp: *const types.Display) ![]u8 {
        const layer = if (self.annotations.items.items.len == 0) null else self.compose(true, null) orelse return error.NoLayer;
        defer if (layer) |img| self.allocator.free(img.pixels);
        return hdr_png.encode(self.allocator, disp, self.selection, self.rotation, if (layer) |img| img.pixels else null);
    }

    fn end_output(self: *OverlaySession, dest: Destination) void {
        const id: toolbar.ToolbarButtonId = if (dest == .clipboard) .action_ok else .action_save;
        self.emit(.output, @backingInt(id));
        self.close_capture(if (dest == .clipboard) .copy else .save);
    }

    // A native dialog can dispatch messages, including the end of this
    // capture. Only finish the session that produced the image.
    fn output(self: *OverlaySession, dest: Destination) bool {
        const session = self.stream.session;
        const panel = if (dest == .dialog) self.platform.save_panel else null;
        if (panel) |show| show(self.platform.context, true);
        const ok = self.write_output(dest);
        if (self.is_active() and session == self.stream.session) {
            if (ok) self.end_output(dest) else if (panel) |show| show(self.platform.context, false);
        }
        return ok;
    }

    // Freeze both representations before releasing the platform's frame. Keep
    // the 8-bit path for SDR-only clipboard readers, even in HDR mode.
    fn write_output(self: *OverlaySession, dest: Destination) bool {
        const ctx = self.platform.context;
        const also_save = self.cfg.also_save_on_copy;
        const format = self.cfg.default_format;
        const hdr = if (!self.pin_edit and self.cfg.hdr_output) self.platform.hdr_output else null;
        const disp = &self.displays.displays[@intCast(self.active_display)];
        if (hdr != null and disp.is_hdr and disp.hdr_rgba16f == null) {
            _ = self.ensure_cpu_pixels() orelse return false;
        }
        if (hdr != null and disp.hdr_rgba16f != null) {
            const send = hdr.?;
            const png = self.encode_hdr(disp) catch {
                _ = send(ctx, null, 0, 4, null, 0, 0);
                return false;
            };
            defer self.allocator.free(png);
            const sdr = if (dest == .clipboard) self.build_output_image() orelse return false else null;
            defer if (sdr) |img| self.allocator.free(img.pixels);
            const w = self.selection.width();
            const h = self.selection.height();
            if (!send(ctx, png.ptr, png.len, @backingInt(dest), if (sdr) |img| img.pixels.ptr else null, w, h)) return false;
            if (dest != .clipboard or !also_save) return true;
            self.end_output(dest);
            _ = send(ctx, png.ptr, png.len, @backingInt(Destination.automatic), null, w, h);
            return true;
        }
        const img = self.build_output_image() orelse return false;
        self.remember_history(img);
        if (hdr) |send| _ = send(ctx, null, 0, 3, null, 0, 0);
        switch (dest) {
            .clipboard => {
                const copy = self.platform.clipboard_write_image orelse return false;
                if (!copy(ctx, img.pixels.ptr, img.width, img.height, img.width)) return false;
                if (!also_save) return true;
                self.end_output(dest);
            },
            .dialog => {
                const save = self.platform.image_save_dialog orelse return false;
                return save(ctx, "", img.pixels.ptr, img.width, img.height, img.width);
            },
            .automatic => {},
        }
        const save = self.platform.image_save_file orelse return dest == .clipboard;
        return save(ctx, "", format, img.pixels.ptr, img.width, img.height, img.width) or dest == .clipboard;
    }

    // Hand out the next history image for pinning (borrowed, not owned).
    // The global pin hotkey walks the same history as the toolbar button.
    pub fn history_pin(self: *OverlaySession, px: *?[*]const u32, w: *i32, h: *i32) bool {
        const hist = &self.history;
        if (hist.cursor >= hist.count) return false;
        const i = hist.count - 1 - hist.cursor;
        hist.cursor += 1;
        px.* = hist.pixels[i].?.ptr;
        w.* = hist.width[i];
        h.* = hist.height[i];
        return true;
    }

    // A finished screenshot joins the history; a fresh capture resets the
    // pin cursor to the newest image. Ownership of the pixels moves in.
    fn remember_history(self: *OverlaySession, img: capture_image.Image) void {
        const h = &self.history;
        if (h.count == h.pixels.len) {
            self.allocator.free(h.pixels[0].?);
            var i: usize = 0;
            while (i < h.pixels.len - 1) : (i += 1) {
                h.pixels[i] = h.pixels[i + 1];
                h.width[i] = h.width[i + 1];
                h.height[i] = h.height[i + 1];
            }
            h.pixels[h.pixels.len - 1] = null;
        }
        h.pixels[h.count] = img.pixels;
        h.width[h.count] = img.width;
        h.height[h.count] = img.height;
        h.count += 1;
        h.cursor = 0;
    }

    // Keep the original image and history until the pin accepts the result.
    fn finish_pin(self: *OverlaySession) void {
        const create = self.platform.pin_create orelse return;
        const session = self.stream.session;
        const sel = self.selection;
        const disp_idx = self.active_display;
        const replace = self.pin_edit and self.stitch_canvas.len == 0;
        const save = !replace and self.cfg.also_save_on_copy;
        const hdr = if (save and self.cfg.hdr_output) self.platform.hdr_output else null;
        const disp = &self.displays.displays[@intCast(disp_idx)];

        // Pin the newest history image first; later pins walk back to the oldest.
        const from_history = !replace and self.history.cursor < self.history.count;
        var img: capture_image.Image = undefined;
        if (from_history) {
            const h = &self.history;
            const i = h.count - 1 - h.cursor;
            h.cursor += 1;
            img = .{ .pixels = h.pixels[i].?, .width = h.width[i], .height = h.height[i] };
        } else {
            img = self.build_output_image() orelse return;
            self.remember_history(img);
        }
        const frame: Rect = if (from_history)
            .{ .left = sel.left, .top = sel.top, .right = sel.left + img.width, .bottom = sel.top + img.height }
        else sel;
        const png = if (hdr != null and disp.hdr_rgba16f != null) self.encode_hdr(disp) catch {
            _ = hdr.?(self.platform.context, null, 0, 4, null, 0, 0);
            return;
        } else null;
        defer if (png) |bytes| self.allocator.free(bytes);
        const ctx = self.platform.context;
        if (!create(ctx, disp_idx, frame, img.pixels.ptr, img.width, img.height, img.width)) return;
        if (!self.is_active() or session != self.stream.session) return;
        self.emit(.output, @backingInt(toolbar.ToolbarButtonId.action_pin));
        self.close_capture(.pin);
        if (from_history or !save) return;
        if (png) |bytes| {
            _ = hdr.?(ctx, bytes.ptr, bytes.len, 0, null, img.width, img.height);
        } else {
            if (hdr) |send| _ = send(ctx, null, 0, 3, null, 0, 0);
            if (self.platform.image_save_file) |write| {
                _ = write(ctx, "", self.cfg.default_format, img.pixels.ptr, img.width, img.height, img.width);
            }
        }
    }

    // Recording and scrolling both use the visible, axis-aligned desktop region.
    fn usable_region(area: Rect) bool {
        return area.width() >= 16 and area.height() >= 16;
    }

    fn capture_region(self: *const OverlaySession) ?Rect {
        if (self.pin_edit) return null;
        const disp = &self.displays.displays[@intCast(self.active_display)];
        const sel = self.rotation.bounds(self.selection, .{ .right = disp.pixel_width, .bottom = disp.pixel_height });
        return if (usable_region(sel)) sel else null;
    }

    pub fn finish_record(self: *OverlaySession, as_gif: bool) void {
        if (!self.platform.can_record()) return;
        const sel = self.capture_region() orelse return;
        self.emit(.output, @backingInt(toolbar.ToolbarButtonId.action_rec));
        const disp_idx = self.active_display;
        self.cancel();
        self.platform.record_start.?(self.platform.context, disp_idx, sel, as_gif);
    }

    // Enter honors the original command's destinations. A toolbar save
    // or pin explicitly overrides those destinations.
    pub fn send_scroll(self: *OverlaySession, pixels: []const u32, width: i32, height: i32) bool {
        const reply = self.scroll_reply orelse return false;
        self.scroll_reply = null;
        if (reply.copy(pixels, width, height)) return true;
        self.scroll_reply = reply;
        return false;
    }

    pub fn finish_scroll(self: *OverlaySession, action: types.CaptureAction) void {
        const reply = self.scroll_reply orelse return;
        self.scroll_reply = null;
        _ = reply.sink(reply.ctx, reply.display, reply.region, null, null, 0, action, true);
    }

    // Do not report cancellation just because the scrolling toolbar has
    // taken over. A rejected start or a cancelled stitch completes it once.
    pub fn finish_long_capture(self: *OverlaySession) void {
        if (self.scroll_reply != null) return;
        const start = self.platform.long_capture_start orelse return;
        const index = self.active_display;
        const sel = self.capture_region() orelse return;
        self.emit(.output, @backingInt(toolbar.ToolbarButtonId.action_long));
        if (self.sink) |notify| {
            self.scroll_reply = .{ .sink = notify, .ctx = self.sink_ctx, .display = index, .region = sel };
            self.sink = null;
            self.sink_ctx = null;
        }
        self.cancel();
        if (!start(self.platform.context, index, sel)) self.finish_scroll(.cancel);
    }

    // Run local OCR on the selected region and either show panel or copy directly.
    fn finish_ocr(self: *OverlaySession, copy_only: bool) void {
        if (!self.has_ocr()) return;
        self.emit(.output, @backingInt(if (copy_only) toolbar.ToolbarButtonId.action_ocr_copy else toolbar.ToolbarButtonId.action_ocr));
        if (!copy_only and self.platform.ocr_panel != null) {
            if (self.ocr_open) return self.dismiss_ocr(true);
            self.ocr_open = true;
            self.dirty_toolbar = true;
            return;
        }
        if (self.ocr_busy) {
            self.ocr_copy_pending = true;
            self.ocr_open = true;
            return;
        }
        const img = self.build_output_image() orelse return;
        defer self.allocator.free(img.pixels);
        if (self.recognize_output(img.pixels.ptr, img.width, img.height, copy_only, self.stitch_canvas.len != 0)) self.cancel();
    }

    pub fn ocr_copied(self: *OverlaySession) void {
        if (self.ocr_open) self.close_capture(.text);
    }

    // The result belongs to the operation that queued it. A user can start
    // a new capture while the recognition worker is still running.
    pub fn recognize_output(self: *OverlaySession, px: [*]const u32, width: i32, height: i32, copy: bool, scrolling: bool) bool {
        const run = self.platform.ocr_recognize_async orelse return false;
        if (self.recognition != null) return false;
        var reply: ?CaptureReply = if (scrolling) self.scroll_reply else if (self.sink) |sink|
            .{ .sink = sink, .ctx = self.sink_ctx, .display = self.active_display, .region = self.selection }
        else
            null;
        if (reply) |*dest| {
            dest.region.right = dest.region.left + width;
            dest.region.bottom = dest.region.top + height;
        }
        self.recognition = .{ .reply = reply, .scrolling = scrolling, .copy = copy };
        if (!run(self.platform.context, px, width, height, width, recognition_done, self)) {
            self.recognition = null;
            return false;
        }
        if (scrolling) self.scroll_reply = null else {
            self.sink = null;
            self.sink_ctx = null;
        }
        return true;
    }

    fn recognition_done(text: [*]const u8, len: usize, ok: bool, ctx: ?*anyopaque) callconv(.c) void {
        const self: *OverlaySession = @ptrCast(@alignCast(ctx orelse return));
        const job = self.recognition orelse return;
        self.recognition = null;
        const p = self.platform;
        var action: types.CaptureAction = .failure;
        if (ok and len > 0) {
            if (!job.copy and p.ocr_show_result != null) {
                p.ocr_show_result.?(p.context, text, len);
                action = .view;
            } else if (p.clipboard_write_text) |write| {
                if (write(p.context, text, len)) action = .text;
            }
        }
        if (job.reply) |r| _ = r.sink(r.ctx, r.display, r.region, null, null, 0, action, job.scrolling);
    }

    pub fn dismiss_ocr(self: *OverlaySession, notify: bool) void {
        if (!self.ocr_open) return;
        self.ocr_open = false;
        self.ocr_copy_pending = false;
        self.ocr_revision = 0;
        if (notify) {
            if (self.platform.ocr_panel) |panel| panel(self.platform.context, -1, .{}, null, 0);
        }
    }

    // One outstanding request per session. Coalesce changes while a worker runs
    // and re-read only after the user finishes dragging or editing.
    fn follow_ocr(self: *OverlaySession) void {
        if (!self.ocr_open or self.ocr_busy or self.phase != .editing or self.sliding or
            self.is_editing_text() or self.selection.is_empty()) return;
        const panel = self.platform.ocr_panel orelse return;
        if (self.ocr_copy_pending) {
            self.ocr_copy_pending = false;
            return self.finish_ocr(true);
        }
        if (self.ocr_revision == self.revision and self.ocr_session == self.stream.session) return;
        const recognize = self.platform.ocr_recognize_async orelse return;
        if (self.ocr_revision != 0) panel(self.platform.context, -1, .{}, null, 0);
        self.ocr_session = self.stream.session;
        self.ocr_revision = self.revision;
        const img = self.build_output_image() orelse return self.dismiss_ocr(true);
        defer self.allocator.free(img.pixels);
        self.ocr_busy = true;
        if (!recognize(self.platform.context, img.pixels.ptr, img.width, img.height, img.width, panel_result, self)) {
            panel_result("", 0, false, self);
        }
    }

    fn panel_result(text: [*]const u8, len: usize, ok: bool, ctx: ?*anyopaque) callconv(.c) void {
        const self: *OverlaySession = @ptrCast(@alignCast(ctx orelse return));
        self.ocr_busy = false;
        if (!self.ocr_open) return;
        if (self.phase != .editing or self.sliding or self.is_editing_text()) {
            self.ocr_revision = 0;
            return;
        }
        if (self.ocr_session != self.stream.session or self.ocr_revision != self.revision)
            return self.follow_ocr();
        if (self.ocr_copy_pending) {
            self.ocr_copy_pending = false;
            if (ok and len != 0) {
                if (self.platform.clipboard_write_text) |copy| {
                    if (copy(self.platform.context, text, len)) return self.close_capture(.text);
                }
            }
        }
        const display = self.displays.displays[@intCast(self.active_display)];
        const bounds = self.rotation.bounds(self.selection, .{ .right = display.pixel_width, .bottom = display.pixel_height });
        const panel = self.platform.ocr_panel orelse return;
        panel(self.platform.context, self.active_display, bounds, text, if (ok) len else 0);
    }

    fn display_cursor(self: *const OverlaySession) Point {
        const d = &self.displays.displays[@intCast(self.active_display)];
        return .{
            .x = std.math.clamp(self.cursor.x, 0, d.pixel_width - 1),
            .y = std.math.clamp(self.cursor.y, 0, d.pixel_height - 1),
        };
    }

    // A clipped tile has the same edge behavior as a frozen display. Retain
    // full display coordinates for placement and use local ones for sampling.
    fn picker_source(self: *OverlaySession, point: *Point) ?types.Display {
        const d = &self.displays.displays[@intCast(self.active_display)];
        point.* = self.display_cursor();
        if ((self.color_pick_only and self.cfg.picker_live) or
            (d.pixels_bgra == null and d.native_texture != null))
        {
            if (self.platform.picker_sample) |read| {
                const tile = Rect{
                    .left = @max(0, point.x - 12),
                    .right = @min(d.pixel_width, point.x + 13),
                    .top = @max(0, point.y - 9),
                    .bottom = @min(d.pixel_height, point.y + 10),
                };
                if (self.picker_ready or read(self.platform.context, self.active_display, tile, &self.picker_tile)) {
                    self.picker_ready = false;
                    point.x -= tile.left;
                    point.y -= tile.top;
                    return .{ .pixels_bgra = &self.picker_tile, .stride_pixels = tile.width(), .pixel_width = tile.width(), .pixel_height = tile.height() };
                }
            }
        }
        return (self.ensure_cpu_pixels() orelse return null).*;
    }

    // Stationary cursors still sample animated content. Avoid re-rasterizing
    // the readout unless a pixel changed or the copy confirmation expired.
    pub fn refresh_picker(self: *OverlaySession) void {
        if (!self.color_pick_only or self.phase == .idle) return;
        if (self.picker_length != 0 and self.picker_feedback().len == 0) self.dirty_magnifier = true;
        if (!self.cfg.picker_live or self.platform.picker_sample == null) return;
        const previous = self.picker_tile;
        var pt: Point = undefined;
        const d = self.picker_source(&pt) orelse return;
        if (d.pixels_bgra.? != self.picker_tile[0..].ptr) return;
        const count: usize = @intCast(d.pixel_width * d.pixel_height);
        if (!std.mem.eql(u32, self.picker_tile[0..count], previous[0..count])) self.dirty_magnifier = true;
        self.picker_ready = self.dirty_magnifier;
    }

    fn picker_feedback(self: *OverlaySession) []const u8 {
        if (self.picker_length != 0) {
            if (self.platform.now_ms) |clock| {
                if (clock(self.platform.context) < self.picker_until) return self.picker_copied[0..self.picker_length];
            }
            self.picker_length = 0;
        }
        return "";
    }

    // Copy HEX or RGB color string under cursor to clipboard.
    fn copy_cursor_color(self: *OverlaySession) void {
        var pt: Point = undefined;
        const disp = self.picker_source(&pt) orelse return;
        const cx = pt.x;
        const cy = pt.y;
        const px = disp.pixels_bgra.?[@as(usize, @intCast(cy)) * @as(usize, @intCast(disp.stride_pixels)) + @as(usize, @intCast(cx))];
        var buf: [32]u8 = undefined;
        const text = toolbar.color_label(&buf, px, self.show_hex);

        if (self.platform.clipboard_write_text) |copy_txt| {
            if (copy_txt(self.platform.context, text.ptr, text.len)) {
                if (!self.color_pick_only) return self.close_capture(.text);
                @memcpy(self.picker_copied[0..text.len], text);
                self.picker_length = text.len;
                if (self.platform.now_ms) |clock| self.picker_until = clock(self.platform.context) + 950;
            }
        }
    }

    // Synchronize retained compositor layers with collision-free UI placement.
    pub fn flush_layers(self: *OverlaySession) void {
        if (self.phase == .idle) return;
        if (!self.dirty_layers and !self.dirty_canvas and !self.dirty_toolbar and !self.hover_main and !self.hover_prop and !self.dirty_popup and !self.dirty_tooltip and !self.dirty_magnifier and !self.dirty_badge) {
            return;
        }

        if (self.platform.ime_set_caret) |ime| {
            if (self.text_caret(self.active_display)) |caret| {
                if (!self.ime_active or self.dirty_canvas) {
                    self.ime_active = true;
                    ime(self.platform.context, self.active_display, caret);
                }
            } else if (self.ime_active) {
                self.ime_active = false;
                ime(self.platform.context, self.active_display, .{});
            }
        }
        const disp_idx = self.active_display;
        const disp = &self.displays.displays[@intCast(disp_idx)];
        const full = Rect{ .left = 0, .top = 0, .right = disp.pixel_width, .bottom = disp.pixel_height };
        const s = disp.scale_factor;
        const rotated = self.rotation.radians != 0;
        const sel = self.rotation.bounds(self.selection, full);
        const has_sel = !sel.is_empty();

        // A worker's snapshot can go stale even if the host has no compositor.
        if ((self.dirty_layers or self.dirty_toolbar) and !sel.equals(self.canvas_area)) {
            self.dirty_canvas = true;
            if (usable_region(sel) != usable_region(self.canvas_area)) self.dirty_toolbar = true;
        }
        const updated = self.dirty_canvas;
        if (updated or self.dirty_badge) self.revision +%= 1;
        defer self.damage = null;
        if (self.platform.layer_get == null or self.platform.layer_set_box == null) {
            self.canvas_area = sel;
            return self.finish_frame(updated);
        }
        const layer_get = self.platform.layer_get.?;
        const set_box = self.platform.layer_set_box.?;
        const upload = self.platform.layer_upload_dirty;
        const pal = ui_style.UiPalette.from_theme(self.cfg.is_dark());
        const pstate = self.current_prop_state();

        // 1. Update 4 zero-upload dim rectangles, 4 frame borders, toolbar, propbar, and 8 handles.
        if (self.dirty_layers or self.dirty_toolbar) {
            const dim_t = layer_get(self.platform.context, disp_idx, .dim_top);
            const dim_b = layer_get(self.platform.context, disp_idx, .dim_bottom);
            const dim_l = layer_get(self.platform.context, disp_idx, .dim_left);
            const dim_r = layer_get(self.platform.context, disp_idx, .dim_right);

            if (has_sel and !rotated and !self.pin_edit) {
                set_box(self.platform.context, dim_t, .{ .left = 0, .top = 0, .right = full.right, .bottom = sel.top }, 255, sel.top > 0);
                set_box(self.platform.context, dim_b, .{ .left = 0, .top = sel.bottom, .right = full.right, .bottom = full.bottom }, 255, sel.bottom < full.bottom);
                set_box(self.platform.context, dim_l, .{ .left = 0, .top = sel.top, .right = sel.left, .bottom = sel.bottom }, 255, sel.left > 0);
                set_box(self.platform.context, dim_r, .{ .left = sel.right, .top = sel.top, .right = full.right, .bottom = sel.bottom }, 255, sel.right < full.right);
            } else {
                set_box(self.platform.context, dim_t, full, 255, !self.color_pick_only and !self.pin_edit);
                set_box(self.platform.context, dim_b, .{}, 255, false);
                set_box(self.platform.context, dim_l, .{}, 255, false);
                set_box(self.platform.context, dim_r, .{}, 255, false);
            }

            const bw: i32 = @max(@as(i32, @intFromFloat(@round(1.5 * s))), 1);
            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .frame_top), .{ .left = sel.left - bw, .top = sel.top - bw, .right = sel.right + bw, .bottom = sel.top }, 255, has_sel and !rotated);
            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .frame_bottom), .{ .left = sel.left - bw, .top = sel.bottom, .right = sel.right + bw, .bottom = sel.bottom + bw }, 255, has_sel and !rotated);
            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .frame_left), .{ .left = sel.left - bw, .top = sel.top, .right = sel.left, .bottom = sel.bottom }, 255, has_sel and !rotated);
            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .frame_right), .{ .left = sel.right, .top = sel.top, .right = sel.right + bw, .bottom = sel.bottom }, 255, has_sel and !rotated);

            // Sampling must also expose the pixels underneath both bars.
            const show_tb = !self.sampling_color and (self.phase == .editing or self.phase == .drawing_anno or self.phase == .moving_anno or self.phase == .grabbing_endpoint);
            const show_props = show_tb and (self.active_tool != .none or self.picked_anno != null);
            const previous_bar = self.tb_layout.bar_rect;
            if (show_tb) self.tb_layout = toolbar.ToolbarLayout.compute(sel, self.control_bounds(), s, show_props, pstate, self.bar_position);
            // The bar may flip above the selection when the region sits near the
            // bottom edge. Always repaint it at its new position so the layer
            // never shows stale content from the previous placement.
            if (show_tb and !previous_bar.is_empty() and !self.tb_layout.bar_rect.is_empty() and !previous_bar.equals(self.tb_layout.bar_rect))
                self.dirty_toolbar = true;
            if (self.phase == .choosing or self.phase == .dragging_select) self.tb_layout = .{};

            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .toolbar), self.tb_layout.bar_rect, 255, show_tb);
            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .propbar), self.tb_layout.prop_rect, 255, show_props and !self.tb_layout.prop_rect.is_empty());

            // All eight handles share one tiny tile. Moving or resizing the
            // selection only changes their layer positions.
            const edge = @max(3, @as(i32, @intFromFloat(@round(7 * s))) | 1);
            const tilt = self.rotation.c != 0 and self.rotation.s != 0;
            const angle = if (tilt) self.rotation.radians else 0;
            const side = if (tilt) @as(i32, @intFromFloat(@ceil(1.414214 * @as(f32, @floatFromInt(edge))))) | 1 else edge;
            const half = @divTrunc(side, 2);
            const tile = Rect{ .right = side, .bottom = side };
            const redraw = show_tb and (self.handle_size != edge or self.handle_display != disp_idx or self.handle_angle != angle);
            if (redraw) {
                const len: usize = @intCast(side * side);
                const src_len: usize = @intCast(edge * edge);
                const needed = if (tilt) len + src_len else len;
                if (!self.prepare_scratch(&self.handles_buf, needed)) return;
                const src = if (tilt) self.handles_buf[len..][0..src_len] else self.handles_buf[0..src_len];
                const frame = Rect{ .right = edge, .bottom = edge };
                @memset(src, 0xff000000 | pal.frame_blue);
                draw.draw_frame(&.{ .pixels = src.ptr, .stride = edge, .clip = frame }, frame, 1, 0xffffff, 255);
                if (tilt) rotation_ui.rotate_label(self.rotation, src, edge, edge, self.handles_buf[0..len], side, side);
                self.handle_size = edge;
                self.handle_display = disp_idx;
                self.handle_angle = angle;
            }
            for (annotation.box_handles(self.selection), 0..) |coord, i| {
                const pt = self.rotation.map(self.selection, coord, false);
                const h = layer_get(self.platform.context, disp_idx, @fromBackingInt(@intCast(@backingInt(types.LayerKind.handles) + i)));
                if (redraw) {
                    if (upload) |fn_up| fn_up(self.platform.context, h, tile, self.handles_buf.ptr, side, side, side);
                }
                set_box(self.platform.context, h, .{ .left = pt.x - half, .top = pt.y - half, .right = pt.x - half + side, .bottom = pt.y - half + side }, 255, show_tb and has_sel and !self.pin_edit);
            }
        }

        // 2. Empty selections never allocate an annotation backing store.
        const live_ptr: ?*const annotation.Annotation = if (self.live_anno) |*l| l else null;
        var area = if (self.dirty_canvas and has_sel) self.annotations.preview_bounds(live_ptr, sel, s) else Rect{};
        // Reuse the canvas while an object shrinks or grows. Repacking a
        // large stroke at every grid boundary introduces periodic stalls.
        if (self.damage != null and sel.equals(self.canvas_area) and !area.is_empty()) {
            if (self.canvas_bounds.intersect(area).equals(area)) {
                area = self.canvas_bounds;
            } else if (area.width() * area.height() >= @divTrunc(sel.width() * sel.height(), 3)) {
                area = sel;
            } else {
                area = area.unite(self.canvas_bounds).inflate(64).intersect(sel);
            }
        }
        if (self.dirty_canvas and area.is_empty()) {
            set_box(self.platform.context, layer_get(self.platform.context, disp_idx, .canvas), .{}, 255, false);
            self.canvas_area = sel;
            self.canvas_bounds = .{};
            self.dirty_canvas = false;
        }
        if (self.dirty_canvas and has_sel) {
            if (upload) |fn_up| {
                const cw = area.width();
                const ch = area.height();
                const needed: usize = @intCast(cw * ch);
                if (self.canvas_buf.len < needed) {
                    self.canvas_buf = self.allocator.realloc(self.canvas_buf, needed) catch return;
                }
                if (self.canvas_buf.len >= needed) {
                    var surf = draw.Surface{
                        .pixels = self.canvas_buf.ptr,
                        .stride = cw,
                        .origin_x = area.left,
                        .origin_y = area.top,
                        .clip = area,
                        .viewport = area,
                    };
                    var bg_surf_val: draw.Surface = undefined;
                    var bg_ptr: ?*const draw.Surface = null;
                    const source = if (disp.pixels_bgra != null or self.annotations.needs_background(live_ptr))
                        self.ensure_cpu_pixels()
                    else
                        null;
                    if (source) |cpu_d| {
                        bg_surf_val = .{
                            .pixels = @constCast(cpu_d.pixels_bgra.?),
                            .stride = cpu_d.stride_pixels,
                            .clip = full,
                        };
                        bg_ptr = &bg_surf_val;
                        surf.background = bg_ptr;
                    }
                    const layer = layer_get(self.platform.context, disp_idx, .canvas);
                    const reuse = area.equals(self.canvas_bounds) and sel.equals(self.canvas_area);
                    const repaint = if (reuse) self.damage orelse Damage{ .outer = area } else Damage{ .outer = area };
                    var patches: Damage.Patches = undefined;
                    const changed = repaint.patches(area, &patches);
                    for (changed) |clip| {
                        if (clip.is_empty()) continue;
                        surf.clip = clip;
                        self.annotations.render_all(live_ptr, &surf, bg_ptr, s, self.platform);
                        if (self.picked_anno) |p_idx| {
                            if (p_idx < self.annotations.items.items.len) {
                                const picked = &self.annotations.items.items[p_idx];
                                if (self.number_editor != null) {
                                    const frame = picked.number_box(s).inflate(@intFromFloat(@ceil(3 * s)));
                                    draw.draw_frame(&surf, frame, @max(1, @as(i32, @intFromFloat(@round(2 * s)))), ui_style.selection_rgb, 255);
                                } else picked.render_pick_handles(&surf, s);
                                // Editing feedback belongs only on the preview canvas.
                                if (self.is_editing_text()) {
                                    const caret = self.caret_rect(p_idx);
                                    if (self.text_cursor.anchor != self.text_cursor.offset) {
                                        var at = @min(self.text_cursor.anchor, self.text_cursor.offset);
                                        const last = @max(self.text_cursor.anchor, self.text_cursor.offset);
                                        const height = picked.row_height(s);
                                        var top = picked.line_y(s, at);
                                        while (at < last) : (top += height) {
                                            const end = @min(last, picked.line_end(at));
                                            const mark: i32 = if (end < last) @max(2, @divTrunc(height, 4)) else 0;
                                            draw.fill_rect_alpha(&surf, .{
                                                .left = picked.text_x(self.platform, s, at),
                                                .right = picked.text_x(self.platform, s, end) + mark,
                                                .top = top,
                                                .bottom = top + height,
                                            }, ui_style.selection_rgb, 96);
                                            at = end + 1;
                                        }
                                    } else if (self.platform.ime_set_caret != null) {
                                        // AppKit draws its own caret with the composition layer.
                                        draw.fill_rect(&surf, caret, ui_style.selection_rgb);
                                    }
                                }
                            }
                        }
                    }
                    // Finish the entire surface before a retained tile is
                    // copied. Several narrow patches can share one tile.
                    for (changed) |clip| {
                        if (clip.is_empty()) continue;
                        fn_up(self.platform.context, layer, .{
                            .left = clip.left - area.left,
                            .top = clip.top - area.top,
                            .right = clip.right - area.left,
                            .bottom = clip.bottom - area.top,
                        }, self.canvas_buf.ptr, cw, ch, cw);
                    }
                    self.canvas_bounds = area;
                    self.canvas_area = sel;
                    set_box(self.platform.context, layer, area, 255, true);
                }
            }
        }

        // 3. Upload toolbar & property bar only when UI state changes.
        if ((self.dirty_toolbar or self.hover_main or self.hover_prop) and self.phase != .choosing) {
            if (upload) |fn_up| {
                const bw = self.tb_layout.bar_rect.width();
                const bh = self.tb_layout.bar_rect.height();
                if ((self.dirty_toolbar or self.hover_main) and bw > 0 and bh > 0) {
                    const needed: usize = @intCast(bw * bh);
                    if (self.prepare_surface(&self.toolbar_buf, needed)) |old| {
                        defer self.allocator.free(old);
                        toolbar.render_toolbar(
                            self.toolbar_buf,
                            &self.tb_layout,
                            self.active_tool,
                            self.hover.button(),
                            self.pressed,
                            self.actions(),
                            pal,
                        );
                        fn_up(self.platform.context, layer_get(self.platform.context, disp_idx, .toolbar), .{ .left = 0, .top = 0, .right = bw, .bottom = bh }, self.toolbar_buf.ptr, bw, bh, bw);
                    }
                }

                const pw = self.tb_layout.prop_rect.width();
                const ph = self.tb_layout.prop_rect.height();
                if ((self.dirty_toolbar or self.hover_prop) and pw > 0 and ph > 0) {
                    const needed: usize = @intCast(pw * ph);
                    if (self.prepare_surface(&self.propbar_buf, needed)) |old| {
                        defer self.allocator.free(old);
                        toolbar.render_propbar(self.propbar_buf, &self.tb_layout, pstate, self.cfg, pal, self.platform, self.hover.rect);
                        fn_up(self.platform.context, layer_get(self.platform.context, disp_idx, .propbar), .{ .left = 0, .top = 0, .right = pw, .bottom = ph }, self.propbar_buf.ptr, pw, ph, pw);
                    }
                }
            }
        }

        // 4. Retain the menu while its description appears on a separate layer.
        // The host copies each upload, so both use one scratch buffer.
        if (self.dirty_popup) {
            const layer = layer_get(self.platform.context, disp_idx, .popup);
            const r = if (self.size_editor) |editor| editor.rect else self.popup.rect;
            if (!r.is_empty()) {
                const needed: usize = @intCast(r.width() * r.height());
                if (!self.prepare_scratch(&self.tooltip_buf, needed)) return;
                if (self.size_editor) |editor| editor.render(self.tooltip_buf, pal, s, self.platform) else toolbar.render_popup(self.tooltip_buf, self.popup, pstate, pal, self.platform, self.cfg);
                if (upload) |fn_up| fn_up(self.platform.context, layer, .{ .right = r.width(), .bottom = r.height() }, self.tooltip_buf.ptr, r.width(), r.height(), r.width());
            }
            set_box(self.platform.context, layer, r, 255, !r.is_empty());
        }
        if (self.dirty_tooltip) {
            const layer = layer_get(self.platform.context, disp_idx, .tooltip);
            var r = Rect{};
            if (self.tooltip_visible and self.phase == .editing) {
                var buf: [96]u8 = undefined;
                const label = self.hover.label(self.cfg, pstate, &buf);
                const font = types.Font{ .pixel_size = 12.0 * s };
                const sz = if (self.platform.text_measure) |measure| measure(self.platform.context, &font, label.ptr, label.len) else types.Size{};
                const w = sz.width + @as(i32, @intFromFloat(@round(14.0 * s)));
                const h = sz.height + @as(i32, @intFromFloat(@round(8.0 * s)));
                if (sz.width > 0 and sz.height > 0) r = self.tb_layout.tooltip_rect(self.hover.rect, self.popup.rect, self.control_bounds(), w, h, @intFromFloat(@round(6.0 * s)));
                if (!r.is_empty()) {
                    const needed: usize = @intCast(w * h);
                    if (!self.prepare_scratch(&self.tooltip_buf, needed)) return;
                    toolbar.render_tooltip(self.tooltip_buf, w, h, label, &font, pal, self.platform);
                    if (upload) |fn_up| fn_up(self.platform.context, layer, .{ .right = w, .bottom = h }, self.tooltip_buf.ptr, w, h, w);
                }
            }
            set_box(self.platform.context, layer, r, 255, !r.is_empty());
        }

        // 5. Magnifier (avoiding toolbar & screen edge collisions — fixes Issue #103).
        const show_mag = self.size_editor == null and (self.phase == .choosing or self.phase == .dragging_select or
            self.phase == .resizing_select or self.sampling_color);
        const mag_layer = layer_get(self.platform.context, disp_idx, .magnifier);
        if (show_mag and self.dirty_magnifier) {
            const cell: i32 = @max(@as(i32, @intFromFloat(@round((if (self.color_pick_only) @as(f32, 6) else 5) * s))), 3);
            const mw: i32 = 25 * cell + 2;
            const mh: i32 = 19 * cell + 2 + @as(i32, @intFromFloat(@round((if (self.color_pick_only) @as(f32, 64) else 46) * s)));
            // The sampler points down and left. Keep its upper-right
            // handle clear of the preview even above the bottom edge.
            const gap: f32 = if (self.color_pick_only or self.sampling_color) 32 else 18;
            const off: i32 = @intFromFloat(@round(gap * s));
            var mx = self.cursor.x + off;
            var my = self.cursor.y + off;
            if (mx + mw > full.right) mx = self.cursor.x - mw - off;
            if (my + mh > full.bottom) my = self.cursor.y - mh - off;
            mx = @max(0, mx);
            my = @max(0, my);

            // Avoid colliding with the floating toolbar while sampling color.
            const cand = Rect{ .left = mx, .top = my, .right = mx + mw, .bottom = my + mh };
            if (self.sampling_color and !self.tb_layout.bar_rect.is_empty() and !cand.intersect(self.tb_layout.bar_rect).is_empty()) {
                const alt_y = self.cursor.y - mh - off;
                if (alt_y >= 0) my = alt_y;
            }

            if (upload) |fn_up| {
                var point: Point = undefined;
                if (self.picker_source(&point)) |cpu_d| {
                    const needed: usize = @intCast(mw * mh);
                    if (self.prepare_surface(&self.magnifier_buf, needed)) |old| {
                        defer self.allocator.free(old);
                        toolbar.render_magnifier(
                            self.magnifier_buf,
                            mw,
                            mh,
                            &cpu_d,
                            point,
                            self.display_cursor(),
                            s,
                            self.show_hex,
                            if (self.color_pick_only) .{ .copied = self.picker_feedback(), .lang = @intCast(@backingInt(self.cfg.active_language())) } else null,
                            self.platform,
                        );
                        fn_up(self.platform.context, mag_layer, .{ .left = 0, .top = 0, .right = mw, .bottom = mh }, self.magnifier_buf.ptr, mw, mh, mw);
                    }
                }
            }
            self.magnifier_rect = .{ .left = mx, .top = my, .right = mx + mw, .bottom = my + mh };
            set_box(self.platform.context, mag_layer, self.magnifier_rect, 255, true);
        } else if (!show_mag) {
            self.magnifier_rect = .{};
            set_box(self.platform.context, mag_layer, .{}, 255, false);
        }

        // Small retained layers follow the selection's local axes.
        const badge_layer = layer_get(self.platform.context, disp_idx, .size_badge);
        const arrow_layer = layer_get(self.platform.context, disp_idx, .direction);
        if (self.size_editor != null) {
            // The inline fields already show the size. Avoid a sliver of
            // the badge behind the editor near the top of the display.
            set_box(self.platform.context, badge_layer, .{}, 255, false);
            set_box(self.platform.context, arrow_layer, .{}, 255, false);
        } else if (has_sel) {
            set_box(self.platform.context, arrow_layer, .{}, 255, false);
            const size = self.badge_size();
            const changed = size.width != self.last_badge_w or size.height != self.last_badge_h;
            if (changed) self.badge_width = toolbar.badge_width(self.platform, size.width, size.height, null, s);
            const bw = self.badge_width;
            const bh: i32 = @intFromFloat(@round(22.0 * s));
            const gap: i32 = @intFromFloat(@round(4.0 * s));
            var bx = @max(gap, @min(sel.left, full.right - bw - gap));
            var by = if (sel.top - bh - gap >= 0) sel.top - bh - gap else sel.top + gap;

            // If toolbar or propbar flipped above selection and collides with badge, move badge clear of them.
            const badge_cand = Rect{ .left = bx, .top = by, .right = bx + bw, .bottom = by + bh };
            const hits_bar = !self.tb_layout.bar_rect.is_empty() and !badge_cand.intersect(self.tb_layout.bar_rect).is_empty();
            const hits_prop = !self.tb_layout.prop_rect.is_empty() and !badge_cand.intersect(self.tb_layout.prop_rect).is_empty();
            // A late snap can change the badge without a new pointer event.
            const mag = self.magnifier_rect;
            if ((self.phase == .choosing or self.phase == .dragging_select) and !badge_cand.intersect(mag).is_empty()) {
                if (mag.right + gap + bw <= full.right) {
                    bx = mag.right + gap;
                } else if (mag.left >= bw + gap) {
                    bx = mag.left - bw - gap;
                } else if (mag.top >= bh + gap) {
                    by = mag.top - bh - gap;
                } else if (mag.bottom + gap + bh <= full.bottom) {
                    by = mag.bottom + gap;
                }
            } else if (hits_bar or hits_prop) {
                var top_bar = self.tb_layout.bar_rect.top;
                if (!self.tb_layout.prop_rect.is_empty()) {
                    top_bar = @min(top_bar, self.tb_layout.prop_rect.top);
                }
                if (top_bar - bh - gap >= 0) {
                    by = top_bar - bh - gap;
                } else if (sel.left - bw - gap >= 0) {
                    bx = sel.left - bw - gap;
                    by = @max(gap, @min(sel.top, full.bottom - bh - gap));
                }
            }

            if (self.dirty_badge and changed) {
                if (upload) |fn_up| {
                    const needed: usize = @intCast(bw * bh);
                    if (self.prepare_scratch(&self.badge_buf, needed)) {
                        toolbar.render_size_badge(self.badge_buf, bw, bh, size.width, size.height, null, s, self.platform);
                        fn_up(self.platform.context, badge_layer, .{ .left = 0, .top = 0, .right = bw, .bottom = bh }, self.badge_buf.ptr, bw, bh, bw);
                        self.last_badge_w = size.width;
                        self.last_badge_h = size.height;
                    }
                }
            }
            self.badge_rect = .{ .left = bx, .top = by, .right = bx + bw, .bottom = by + bh };
            set_box(self.platform.context, badge_layer, self.badge_rect, 255, true);
        } else {
            self.badge_rect = .{};
            set_box(self.platform.context, badge_layer, .{}, 255, false);
            set_box(self.platform.context, arrow_layer, .{}, 255, false);
        }

        if (self.platform.layer_commit) |commit_fn| commit_fn(self.platform.context);
        self.finish_frame(updated);
    }

    fn finish_frame(self: *OverlaySession, updated: bool) void {
        if (updated and self.phase == .editing) self.emit(.edit, @intCast(self.annotations.items.items.len));
        self.dirty_layers = false;
        self.dirty_canvas = false;
        self.dirty_toolbar = false;
        self.hover_main = false;
        self.hover_prop = false;
        self.dirty_popup = false;
        self.dirty_tooltip = false;
        self.dirty_magnifier = false;
        self.dirty_badge = false;
        if (self.ocr_open) self.follow_ocr();
    }

    // Snapshot annotation before a drag/endpoint edit so the whole drag is 1 undo op.
    fn capture_edit_snapshot(self: *OverlaySession, idx: usize) bool {
        self.clear_edit_snapshot();
        if (idx >= self.annotations.items.items.len) return false;
        self.edit_snapshot = self.annotations.items.items[idx].clone(self.allocator) catch return false;
        return true;
    }

    // Commit saved drag snapshot into undo history.
    fn commit_edit_snapshot(self: *OverlaySession) void {
        if (self.edit_snapshot) |snap| {
            self.edit_snapshot = null;
            if (self.picked_anno) |idx| {
                self.annotations.record_edit(self.allocator, idx, snap) catch {
                    // The list restored the original annotation. Repaint over the drag preview.
                    self.dirty_canvas = true;
                };
            } else {
                var owned = snap;
                owned.deinit(self.allocator);
            }
        }
    }

    fn clear_edit_snapshot(self: *OverlaySession) void {
        if (self.edit_snapshot) |*s| {
            s.deinit(self.allocator);
            self.edit_snapshot = null;
        }
    }

    fn clear_live_anno(self: *OverlaySession) void {
        if (self.live_anno) |*anno| {
            anno.deinit(self.allocator);
            self.live_anno = null;
        }
    }
};

fn snap_trampoline(display_index: i32, rects: [*]const Rect, rect_count: i32, user_data: ?*anyopaque) callconv(.c) void {
    const ptr = user_data orelse return;
    const session: *OverlaySession = @ptrCast(@alignCast(ptr));
    session.on_snap_result(display_index, rects, rect_count);
}

// Recording workers draw into their own BGRA frame without touching UI state.
pub export fn snip_core_click_ring(pixels: [*]u32, w: i32, h: i32, x: f32, y: f32, r: f32, weight: f32, color: u32, alpha: u8) callconv(.c) void {
    const surf = draw.Surface{ .pixels = pixels, .stride = w, .clip = .{ .right = w, .bottom = h } };
    draw.draw_disc(&surf, x, y, r, color, alpha / 4);
    draw.draw_ellipse(&surf, x, y, r, r, weight, color, alpha);
}

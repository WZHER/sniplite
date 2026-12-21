//
// main.zig
//
// C ABI exported entrypoints connecting platform backends to the shared Zig core.
//

const std = @import("std");
pub const types = @import("types.zig");
pub const cpu = @import("cpu.zig");
pub const pixel = @import("pixel.zig");
pub const pin = @import("pin.zig");
pub const draw = @import("draw.zig");
pub const icons = @import("icons.zig");
pub const annotation = @import("annotation.zig");
pub const toolbar = @import("toolbar.zig");
pub const events = @import("events.zig");
pub const overlay = @import("overlay.zig");
pub const stitcher = @import("stitcher.zig");
pub const config = @import("config.zig");
pub const i18n = @import("i18n.zig");
pub const prefs_schema = @import("prefs_schema.zig");
pub const prefs_glyphs = @import("prefs_glyphs.zig");
pub const prefs_ui = @import("prefs_ui.zig");
const record_ui = @import("record_ui.zig");
const update = @import("update.zig");
pub const ocr_table = @import("ocr_table.zig");
pub const rotation = @import("rotation.zig");
pub const hdr_png = @import("hdr_png.zig");
pub const gif_enc = @import("gif_enc.zig");

const NativeSettings = extern struct {
    show_tray: bool,
    autostart: bool,
    open_capture: bool,
    yield_fullscreen: bool,
    pin_top: bool,
    pin_text: bool,
    pin_borderless: bool,
    rec_border: bool,
    rec_cursor: bool,
    app_prefix: bool,
    app_title: bool,
    ocr_table: bool,
    capture_gdi: bool,
    fps: i32,
    rec_quality: i32,
    rec_kbps: i32,
    rec_countdown: i32,
    rec_format: i32,
    rec_audio: i32,
    detect_mode: i32,
    rec_click_fx: bool,
    rec_toolbar: bool,
    hdr_output: bool,
    ocr_enabled: bool,
    save_jpeg: bool,
};

const CoreState = struct {
    platform: types.Platform,
    cfg: config.Config,
    schema_builder: prefs_schema.SchemaBuilder,
    prefs: prefs_ui.PrefsUi,
    session: overlay.OverlaySession,
    baseline: config.Config = undefined,
    active_stitcher: ?stitcher.Stitcher = null,
    active_gif: ?gif_enc.GifEncoder = null,
    gif_delay_offset: usize = 0,

    // A completed capture only touches the INI if a persistent tool changed.
    fn store(self: *CoreState) void {
        if (save_config_file(self)) self.baseline = self.cfg;
    }
};

var core_state: ?CoreState = null;

// C-interop libc file I/O helpers (keeps core binary tiny and portable).
const c_file = struct {
    extern "c" fn _wfopen(path: [*:0]const u16, mode: [*:0]const u16) ?*anyopaque;

    fn open(path: [*:0]const u8, comptime mode: [:0]const u8) ?*anyopaque {
        if (@import("builtin").os.tag != .windows) return fopen(path, mode);
        var wide: [1024]u16 = undefined;
        const text = std.mem.span(path);
        if (text.len >= wide.len) return null;
        const len = std.unicode.utf8ToUtf16Le(&wide, text) catch return null;
        wide[len] = 0;
        return _wfopen(wide[0..len :0], std.unicode.utf8ToUtf16LeStringLiteral(mode));
    }

    extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *anyopaque) usize;
    extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *anyopaque) usize;
    extern "c" fn fclose(stream: *anyopaque) c_int;
};

// Use the same document for loading, saving and moving settings. Host code
// owns path resolution, encoding and atomic replacement. The core only edits
// keys changed since the previous successful write.
const max_ini = 1024 * 1024;

pub export fn snip_core_config_valid(utf8: [*]const u8, size: usize) callconv(.c) bool {
    return size <= max_ini and @import("ini.zig").valid(utf8[0..size]);
}

const Document = struct {
    path: [1024]u8 = undefined,
    bytes: []u8 = undefined,

    fn read(self: *Document, plat: *const types.Platform) bool {
        const get_path = plat.config_path orelse return false;
        const read_file = plat.config_read orelse return false;
        const len = get_path(plat.context, &self.path, self.path.len - 1);
        if (len == 0 or len >= self.path.len) return false;
        self.path[len] = 0;
        var n: usize = 0;
        const bytes = read_file(@ptrCast(&self.path), &n) orelse return false;
        if (!snip_core_config_valid(bytes, n)) {
            std.c.free(bytes);
            return false;
        }
        self.bytes = bytes[0..n];
        return true;
    }

    fn deinit(self: *Document) void {
        std.c.free(self.bytes.ptr);
    }
};

fn load_config_file(plat: *const types.Platform, cfg: *config.Config) void {
    var doc: Document = .{};
    if (!doc.read(plat)) return;
    defer doc.deinit();
    if (doc.bytes.len != 0) cfg.parse_ini(doc.bytes);
}

fn save_config_file(state: *CoreState) bool {
    const replace = state.platform.config_replace orelse return false;
    var doc: Document = .{};
    if (!doc.read(&state.platform)) return false;
    defer doc.deinit();
    const temp = std.heap.c_allocator.alloc(u8, @min(max_ini, doc.bytes.len + 16384)) catch return false;
    defer std.heap.c_allocator.free(temp);
    const merged = state.cfg.merge_changes(&state.baseline, doc.bytes, temp) catch return false;
    if (std.mem.eql(u8, doc.bytes, merged)) return true;
    if (!replace(@ptrCast(&doc.path), merged.ptr, merged.len)) return false;
    // The first edit can move an imported preview to the regular INI.
    refresh_config_path(state);
    return true;
}

// Initialize large structs field by field so the binary doesn't carry empty
// path buffers or an entire widget array as static data.
fn init_defaults(dst: anytype) void {
    const T = @TypeOf(dst.*);
    inline for (comptime std.meta.fieldNames(T)) |name| {
        @field(dst, name) = @field(T{}, name);
    }
}

// Initialize the shared core, CPU SIMD dispatch table, INI config, and overlay controller.
pub export fn snip_core_init(platform: ?*const types.Platform) callconv(.c) bool {
    const plat = platform orelse return false;
    _ = cpu.init_dispatch();

    core_state = .{
        .platform = plat.*,
        .cfg = undefined,
        .prefs = undefined,
        .schema_builder = .{},
        .session = undefined,
    };

    const state = &core_state.?;
    init_defaults(&state.prefs);
    load_settings(state, false);
    state.session = overlay.OverlaySession.init(std.heap.c_allocator, &state.platform, &state.cfg);
    state.prefs.temporary = &state.session.temporary;
    return true;
}

// A new location starts with the current settings. The host uses exclusive
// creation so a pre-existing configuration can only be opened, never replaced.
pub export fn snip_core_config_snapshot(out: [*]u8, capacity: usize) callconv(.c) usize {
    const state = &(core_state orelse return 0);
    if (state.session.is_active()) return 0;
    var doc: Document = .{};
    if (!doc.read(&state.platform)) return 0;
    defer doc.deinit();
    const text = state.cfg.merge_changes(&state.baseline, doc.bytes, out[0..@min(max_ini, capacity)]) catch return 0;
    return text.len;
}

pub export fn snip_core_reload_config() callconv(.c) void {
    const state = &(core_state orelse return);
    load_settings(state, true);
}

fn load_settings(state: *CoreState, reload: bool) void {
    var cfg: config.Config = undefined;
    init_defaults(&cfg);
    if (reload) {
        cfg.system_language = state.cfg.system_language;
        cfg.system_dark = state.cfg.system_dark;
        cfg.pictures = state.cfg.pictures;
    }
    load_config_file(&state.platform, &cfg);
    if (reload) {
        // A different INI may contain an obsolete login setting. Only
        // explicit changes in Preferences should modify the OS login item.
        cfg.autostart = state.cfg.autostart;
        @memset(&state.session.temporary, @splat(0));
    }
    state.cfg = cfg;
    state.baseline = cfg;
    refresh_config_path(state);
}

fn refresh_config_path(state: *CoreState) void {
    if (state.platform.config_path) |path_fn| {
        const len = path_fn(state.platform.context, &state.prefs.config_path, state.prefs.config_path.len);
        state.prefs.config_path[if (len < state.prefs.config_path.len) len else 0] = 0;
    }
}

// Release all resources held by the shared core.
pub export fn snip_core_shutdown() callconv(.c) void {
    if (core_state) |*state| {
        if (state.active_stitcher) |*st| {
            st.deinit();
            state.active_stitcher = null;
        }
        if (state.active_gif) |*g| {
            g.deinit();
            state.active_gif = null;
        }
        state.session.cancel();
        state.session.deinit();
        core_state = null;
    }
}

// Dispatch a global hotkey or menu action into the core state machine.
pub export fn snip_core_on_action(action: types.Action) callconv(.c) void {
    const state = &(core_state orelse return);

    state.session.stream.push(.{ .kind = .action, .detail = @intCast(@backingInt(action)) });
    switch (action) {
        .capture => {
            _ = state.session.begin(false, false, false);
        },
        .quick_capture => {
            if (state.session.begin(false, false, false)) {
                state.session.on_key(&.{ .display_index = 0, .key = .a, .modifiers = types.MOD_CTRL, .is_down = true });
                state.session.on_key(&.{ .display_index = 0, .key = .enter, .modifiers = 0, .is_down = true });
            }
        },
        .color_pick => {
            _ = state.session.begin(true, false, false);
        },
        .ocr_show => {
            if (!state.cfg.ocr_enabled) return;
            _ = state.session.begin(false, true, false);
        },
        .ocr_copy => {
            if (!state.cfg.ocr_enabled) return;
            _ = state.session.begin(false, true, true);
        },
        .toggle_pins => state.session.toggle_pins(),
        .open_settings => {
            if (state.platform.settings_show) |show_fn| show_fn(state.platform.context);
        },
        .quit => {
            state.session.cancel();
            if (state.platform.request_quit) |quit_fn| {
                quit_fn(state.platform.context);
            }
        },
        .long_capture => {
            if (state.session.begin(false, false, false)) state.session.pending_action = .long;
        },
        .pin_clipboard => {},
    }
}

pub export fn snip_core_capture_to(full: bool, rect: ?*const types.Rect, callback: ?overlay.CaptureSink, ctx: ?*anyopaque) callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.capture_to(full, rect, callback orelse return false, ctx);
}

// Forward a normalized pointer event to the active capture overlay.
pub export fn snip_core_on_pointer(event: ?*const types.PointerEvent) callconv(.c) void {
    const state = &(core_state orelse return);
    const ev = event orelse return;
    state.session.on_pointer(ev);
    if (!state.session.is_active() and state.cfg.tool_settings_changed(&state.baseline.tools())) state.store();
}

pub export fn snip_core_pointer_capture_lost() callconv(.c) void {
    const state = &(core_state orelse return);
    state.session.interrupt_pointer();
}

// Forward a normalized keyboard event to the active capture overlay.
pub export fn snip_core_on_key(event: ?*const types.KeyEvent) callconv(.c) void {
    const state = &(core_state orelse return);
    const ev = event orelse return;
    state.session.on_key(ev);
    if (!state.session.is_active() and state.cfg.tool_settings_changed(&state.baseline.tools())) state.store();
}

pub export fn snip_core_text_caret(display: i32, caret: *types.Rect) callconv(.c) bool {
    const state = &(core_state orelse return false);
    caret.* = state.session.text_caret(display) orelse return false;
    return true;
}

// Paste is a single undo step, independent of the preceding keystroke.
pub export fn snip_core_paste_text(text_utf8: ?[*]const u8, text_len: usize) callconv(.c) void {
    const state = &(core_state orelse return);
    const ptr = text_utf8 orelse return;
    state.session.paste_text(ptr[0..text_len]);
}

pub export fn snip_core_on_text_input(text_utf8: ?[*]const u8, text_len: usize) callconv(.c) void {
    const state = &(core_state orelse return);
    const ptr = text_utf8 orelse return;
    state.session.on_text_input(ptr[0..text_len]);
}

// Apply a preference change emitted by the unified OS settings window and persist INI.
pub export fn snip_core_on_pref_changed(
    item_id: u32,
    bool_value: bool,
    int_value: i32,
    text_value: ?[*:0]const u8,
) callconv(.c) void {
    _ = text_value;
    const state = &(core_state orelse return);
    state.session.stream.push(.{ .kind = .preference, .detail = item_id });
    prefs_schema.apply_change(&state.cfg, item_id, bool_value, int_value);
    state.store();

    // Refresh unified settings window immediately if language or theme changed.
    if (item_id == prefs_schema.PREF_ID_LANGUAGE or item_id == prefs_schema.PREF_ID_THEME) {
        if (state.platform.settings_show) |show_fn| show_fn(state.platform.context);
    }
}

// Return pointer to the live declarative Preferences schema for platform UI sync.
pub export fn snip_core_get_pref_schema() callconv(.c) ?*const types.PrefSchema {
    const state = &(core_state orelse return null);
    const StaticHolder = struct {
        var current: types.PrefSchema = undefined;
    };
    StaticHolder.current = state.schema_builder.build(&state.cfg);
    return &StaticHolder.current;
}

// Format OCR bounding-box lines into column-preserving tab-separated text.
pub export fn snip_core_format_ocr_table(
    rects: [*]const types.Rect,
    texts: [*]const [*]const u8,
    lens: [*]const usize,
    line_count: usize,
    out_buf: [*]u8,
    out_cap: usize,
) callconv(.c) usize {
    if (line_count == 0 or out_cap == 0) return 0;
    const alloc = std.heap.c_allocator;
    const lines = alloc.alloc(ocr_table.OcrLine, line_count) catch return 0;
    defer alloc.free(lines);

    for (0..line_count) |i| {
        lines[i] = .{ .rect = rects[i], .text = texts[i][0..lens[i]] };
    }
    const formatted = ocr_table.format_ocr_output(alloc, lines) catch return 0;
    defer alloc.free(formatted);

    const n = @min(formatted.len, out_cap - 1);
    @memcpy(out_buf[0..n], formatted[0..n]);
    out_buf[n] = 0;
    return n;
}

// Flush pending retained-layer updates for the current frame.
pub export fn snip_core_tick(now_ms: f64) callconv(.c) void {
    _ = now_ms;
    const state = &(core_state orelse return);
    if (state.session.color_pick_only) state.session.refresh_picker();
    state.session.flush_layers();
}

pub export fn snip_core_show_tooltip() callconv(.c) void {
    const state = &(core_state orelse return);
    state.session.show_tooltip();
}

pub export fn snip_core_direct_capture() callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.suppress_first_frame;
}

// Commands that open an editor at a fixed rectangle skip pointer snapping.
pub export fn snip_core_requested_selection(box: *types.Rect) callconv(.c) bool {
    const state = &(core_state orelse return false);
    box.* = state.session.requested_selection orelse return false;
    return true;
}

// The global pin hotkey pins the next history image (newest first); a null
// result falls back to the clipboard image.
pub export fn snip_core_history_pin(px: *?[*]const u32, w: *i32, h: *i32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.history_pin(px, w, h);
}

pub export fn snip_core_capture_requires(bounds: types.Rect) callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.requires_display(bounds);
}

pub export fn snip_core_picker_mode() callconv(.c) i32 {
    const state = &(core_state orelse return 0);
    if (state.session.sampling_color) return 3;
    if (!state.session.color_pick_only) return 0;
    return if (state.cfg.picker_live) 2 else 1;
}

pub export fn snip_core_overlay_cursor(display: i32, x: i32, y: i32, marker_width: *i32) callconv(.c) types.Cursor {
    const state = &(core_state orelse return .arrow);
    const kind = state.session.cursor_at(display, .{ .x = x, .y = y });
    if (kind == .marker) marker_width.* = state.session.marker_width();
    return kind;
}

pub export fn snip_core_draw_cursor(kind: types.Cursor, pixels: [*]u32, side: i32) callconv(.c) void {
    if (side < 5 or side > 512) return;
    const n: usize = @intCast(side);
    const buf = pixels[0 .. n * n];
    switch (kind) {
        .rotate => icons.rotation_cursor(buf, n),
        .marker => icons.marker_cursor(buf, n),
        .picker => snip_core_picker_cursor(pixels, side),
        else => @memset(buf, 0),
    }
}

// A white keyline keeps the eyedropper legible on both dark and light pixels.
pub export fn snip_core_picker_cursor(pixels: [*]u32, side: i32) callconv(.c) void {
    if (side < 8 or side > 256) return;
    const surf = draw.Surface{ .pixels = pixels, .stride = side, .clip = .{ .right = side, .bottom = side } };
    @memset(pixels[0..@intCast(side * side)], 0);
    const size: f32 = @floatFromInt(side);
    const d = @max(1.0, size / 32);
    for ([_]f32{ -d, 0, d }) |x| {
        for ([_]f32{ -d, 0, d }) |y| icons.draw_icon(&surf, .sampler, x, y, size, 0xffffff, 255);
    }
    icons.draw_icon(&surf, .sampler, 0, 0, size, 0x151515, 255);
}

// Return true when an interactive capture overlay is active.
pub export fn snip_core_is_capturing() callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.is_active();
}

// Return the active CPU SIMD backend name string.
pub export fn snip_core_simd_name() callconv(.c) [*:0]const u8 {
    return cpu.kernels().name;
}

pub export fn snip_core_version() callconv(.c) [*:0]const u8 {
    return config.product;
}

pub export fn snip_update_check(url: [*:0]const u8, tag: *[24]u8) callconv(.c) update.Status {
    return update.check_release(std.mem.span(url), tag);
}

pub export fn snip_update_auto() callconv(.c) bool {
    return if (core_state) |*s| s.cfg.auto_update else false;
}

// Borrow the validated tag until the next update request.
pub export fn snip_update_available_tag() callconv(.c) ?[*:0]const u8 {
    const state = &(core_state orelse return null);
    const u = &state.prefs.update;
    return if (u.status == .available and u.ready()) @ptrCast(&u.tag) else null;
}

pub export fn snip_update_asset(json: [*]const u8, len: usize, tag: [*:0]const u8, name: [*:0]const u8, sha: *[32]u8) callconv(.c) u32 {
    return update.asset(json[0..len], std.mem.span(tag), std.mem.span(name), sha);
}

pub export fn snip_update_begin(install: bool, tag: *[24]u8) callconv(.c) bool {
    const s = &(core_state orelse return false);
    return s.prefs.update.begin(install, tag);
}

pub export fn snip_update_end(result: update.Status, url: ?[*:0]const u8) callconv(.c) update.Status {
    const s = &(core_state orelse return .invalid);
    const u = &s.prefs.update;
    u.status = if (url) |location| u.checked(std.mem.span(location)) else result;
    return u.status;
}

// Share the same rotated corners and crop geometry with both compositors.
pub export fn snip_core_rotation(display: i32, points: *[4]types.Point) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const s = &state.session;
    if (!s.is_active() or display != s.active_display or s.rotation.radians == 0) return false;
    points.* = s.rotation.corners(s.selection);
    return true;
}

pub export fn snip_core_rotation_band(points: *const [4]types.Point, band: types.Rect, dst: [*]u32, src: [*]const u32, stride: usize, dst_pitch: usize, scale: f32, color: u32) callconv(.c) void {
    rotation.shade(points, band, dst, src, stride, dst_pitch, @max(1.5, 1.5 * scale), color);
}

// Blend one clipped layer into the software backbuffer.
pub export fn snip_core_blend_layer(dst: [*]u32, pitch: usize, src: ?[*]const u32, stride: usize, w: usize, h: usize, color: u32, opacity: u8) callconv(.c) void {
    @import("composite.zig").layer(dst, pitch, src, stride, w, h, color, opacity);
}

// Darken one captured row via the active SIMD backend.
pub export fn snip_core_dim_row(dst: [*]u32, src: [*]const u32, count: usize) callconv(.c) void {
    pixel.dim_row(dst, src, count);
}

pub export fn snip_core_pin_transform(dst: ?[*]u32, src: ?[*]const u32, w: i32, h: i32, op: u32) callconv(.c) bool {
    if (w <= 0 or h <= 0 or op < 1 or op > 4 or dst == null or src == null or dst.? == src.?) return false;
    pin.transform(dst.?, src.?, @intCast(w), @intCast(h), @fromBackingInt(op));
    return true;
}

pub export fn snip_core_pin_zoom(current: f32, steps: i32, longest: i32, initial_fit: f32) callconv(.c) f32 {
    return pin.zoom(current, steps, longest, initial_fit);
}

// The two common pin actions reuse editor shortcuts, including disabled keys.
pub export fn snip_core_pin_key(key: u32, modifiers: u32) callconv(.c) u32 {
    const state = &(core_state orelse return 0);
    const action = state.cfg.editor_binding(&.{ .virtual_key = key, .modifiers = modifiers });
    return switch (action) {
        .copy => 1,
        .save => 2,
        else => 0,
    };
}

pub export fn snip_core_pin_label(command: u32, label: *[32]u8) callconv(.c) void {
    label[0] = 0;
    const state = &(core_state orelse return);
    const text = state.cfg.editor_label(if (command == 1) .copy else .save, label);
    label[text.len] = 0;
}

pub export fn snip_core_pin_default(top: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    state.cfg.pin_always_on_top = top;
    state.store();
}

// Global toggle: pins draw no selection frame at all (neither the
// foreground blue nor the idle gray outline).
pub export fn snip_core_pin_borderless(borderless: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    state.cfg.pin_borderless = borderless;
    state.store();
}

// Keep the current zoom and position whenever the whole pin fits. Only
// constrain the editor, never the floating window restored on exit.
pub export fn snip_core_pin_frame(view: types.Rect, width: i32, height: i32) callconv(.c) types.Rect {
    var w = view.width();
    var h = view.height();
    if (w <= 0 or h <= 0 or width <= 0 or height <= 0) return .{};
    if (w > width) {
        h = @max(1, @divTrunc(h * width, w));
        w = width;
    }
    if (h > height) {
        w = @max(1, @divTrunc(w * height, h));
        h = height;
    }
    const x = std.math.clamp(view.left + @divTrunc(view.width() - w, 2), 0, width - w);
    const y = std.math.clamp(view.top + @divTrunc(view.height() - h, 2), 0, height - h);
    return .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
}

pub export fn snip_core_pin_edit(frame: types.Rect) callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.begin_pin_edit(frame);
}

fn pin_ocr_result(text: [*]const u8, len: usize, ok: bool, _: ?*anyopaque) callconv(.c) void {
    const state = &(core_state orelse return);
    if (!ok or len == 0) return;
    const copy = state.platform.clipboard_write_text orelse return;
    _ = copy(state.platform.context, text, len);
}

pub export fn snip_core_pin_ocr(pixels: [*]const u32, w: i32, h: i32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const recognize = state.platform.ocr_recognize_async orelse return false;
    return state.session.has_ocr() and recognize(state.platform.context, pixels, w, h, w, pin_ocr_result, null);
}

// Resolve per-user preferences without exposing internal Config storage to C.
pub export fn snip_core_settings() callconv(.c) NativeSettings {
    const state = &(core_state orelse return comptime native_settings(&.{}, false));
    return native_settings(&state.cfg, state.session.has_ocr());
}

fn native_settings(cfg: *const config.Config, has_ocr: bool) NativeSettings {
    return .{
        .show_tray = cfg.show_tray_icon,
        .autostart = cfg.autostart,
        .open_capture = cfg.open_capture_on_launch,
        .yield_fullscreen = cfg.yield_hotkey_fullscreen,
        .pin_top = cfg.pin_always_on_top,
        .pin_text = cfg.pin_text_enabled,
        .pin_borderless = cfg.pin_borderless,
        .rec_border = cfg.rec_border,
        .rec_cursor = cfg.rec_cursor,
        .app_prefix = cfg.app_name_prefix,
        .app_title = cfg.app_title_mode != 0,
        .ocr_table = cfg.ocr_preserve_table,
        .capture_gdi = cfg.capture_gdi,
        .fps = config.RECORD_FPS[cfg.frame_rate_index()],
        .rec_quality = @backingInt(cfg.rec_quality),
        .rec_kbps = cfg.rec_kbps,
        .rec_countdown = cfg.rec_countdown,
        .rec_format = @backingInt(cfg.rec_format),
        .rec_audio = cfg.rec_audio,
        .detect_mode = @backingInt(cfg.detect_mode),
        .rec_click_fx = cfg.rec_click_fx,
        .rec_toolbar = cfg.rec_toolbar,
        .hdr_output = cfg.hdr_output,
        .save_jpeg = cfg.default_format == .jpeg,
        .ocr_enabled = cfg.ocr_enabled and has_ocr,
    };
}

pub export fn snip_core_language() callconv(.c) u32 {
    const state = &(core_state orelse return 1);
    return @intCast(@backingInt(state.cfg.active_language()));
}

pub export fn snip_core_translate_for(lang: u32, english: [*:0]const u8) callconv(.c) [*:0]const u8 {
    return i18n.native(i18n.language(lang), english);
}

pub export fn snip_core_translate(english: [*:0]const u8) callconv(.c) [*:0]const u8 {
    return snip_core_translate_for(snip_core_language(), english);
}

// Initial login status belongs to the host. Reading it must not write an INI.
pub export fn snip_core_sync_autostart(enabled: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    state.cfg.autostart = enabled;
    state.baseline.autostart = enabled;
}

pub export fn snip_core_set_autostart(enabled: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    state.cfg.autostart = enabled;
    state.store();
}

pub export fn snip_core_set_system(language: u32, dark: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    state.cfg.system_language = if (language > 0 and language <= 8) i18n.language(language) else .en;
    state.cfg.system_dark = dark;
}

pub export fn snip_core_set_pictures(path: [*:0]const u8) callconv(.c) void {
    const state = &(core_state orelse return);
    const dir = std.mem.span(path);
    if (dir.len >= state.cfg.pictures.len) return;
    @memcpy(state.cfg.pictures[0..dir.len], dir);
    state.cfg.pictures[dir.len] = 0;
}

pub export fn snip_core_block_apps() callconv(.c) [*:0]const u8 {
    const state = &(core_state orelse return "");
    return @ptrCast(&state.cfg.block_apps);
}

pub export fn snip_core_set_block_apps(text: [*:0]const u8) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const list = std.mem.trim(u8, std.mem.span(text), " \t|");
    const previous = state.cfg.block_apps;
    if (!config.Config.set_text(&state.cfg.block_apps, list)) return false;
    if (!save_config_file(state)) {
        state.cfg.block_apps = previous;
        return false;
    }
    state.baseline = state.cfg;
    state.session.stream.push(.{ .kind = .preference });
    return true;
}

// The confirmation checkbox controls only the gesture that opened it.
pub export fn snip_core_disable_exit_ask(source: types.ExitSource) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const previous = state.cfg.exit_ask;
    state.cfg.exit_ask = switch (source) {
        .esc => if (previous == .both or previous == .right_only) .right_only else .never,
        .right => if (previous == .both or previous == .esc_only) .esc_only else .never,
        .close => return false,
    };
    if (!save_config_file(state)) {
        state.cfg.exit_ask = previous;
        return false;
    }
    state.baseline = state.cfg;
    state.session.stream.push(.{ .kind = .preference });
    return true;
}

pub export fn snip_core_prefs_field_rect() callconv(.c) types.Rect {
    const state = &(core_state orelse return .{});
    return state.prefs.native_field_rect();
}

pub export fn snip_core_prefs_field() callconv(.c) u32 {
    const state = &(core_state orelse return 0);
    return @backingInt(state.prefs.field);
}

pub export fn snip_core_prefs_field_text() callconv(.c) [*:0]const u8 {
    const state = &(core_state orelse return "");
    return switch (state.prefs.field) {
        .apply_field => snip_core_block_apps(),
        .choose_save_dir => snip_core_output_dir(false),
        // A new custom directory starts empty. The output itself can still
        // fall back to the screenshot folder until the first Apply.
        .choose_rec_dir => @ptrCast(&state.cfg.rec_dir),
        else => "",
    };
}

pub export fn snip_core_last_dir() callconv(.c) [*:0]const u8 {
    const state = &(core_state orelse return "");
    return @ptrCast(&state.cfg.last_dir);
}

pub export fn snip_core_set_last_dir(path: [*:0]const u8) callconv(.c) void {
    const state = &(core_state orelse return);
    const dir = std.mem.span(path);
    if (!std.mem.eql(u8, dir, std.mem.sliceTo(&state.cfg.last_dir, 0)) and config.Config.set_text(&state.cfg.last_dir, dir))
        state.store();
}

pub export fn snip_core_output_dir(recording: bool) callconv(.c) [*:0]const u8 {
    const state = &(core_state orelse return "");
    return state.cfg.output_dir(recording).ptr;
}

pub export fn snip_core_set_output_dir(recording: bool, path: [*:0]const u8) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const previous = state.cfg;
    if (!state.cfg.set_dir(recording, std.mem.span(path))) return false;
    if (recording) state.cfg.rec_follow_save_dir = false;
    if (!save_config_file(state)) {
        state.cfg = previous;
        return false;
    }
    state.baseline = state.cfg;
    state.session.stream.push(.{ .kind = .preference });
    return true;
}

pub export fn snip_core_bgra_to_bgr24(dst: [*]u8, src: [*]const u32, count: usize) callconv(.c) void {
    pixel.bgra_to_rgb24(dst, src, count);
}

pub export fn snip_core_file_stem(date: *const [6]u16, out: [*]u8, capacity: usize) callconv(.c) bool {
    const state = &(core_state orelse return false);
    if (capacity == 0) return false;
    const name = state.cfg.file_stem(date, out[0 .. capacity - 1]) catch return false;
    out[name.len] = 0;
    return true;
}

// Validate all overrides before changing any active binding. An empty slot
// keeps its current value. "None" explicitly clears a shortcut.
pub export fn snip_core_override_hotkeys(keys: *const config.TemporaryKeys) callconv(.c) bool {
    const state = &(core_state orelse return false);
    var pending = state.session.temporary;
    for (keys, &pending) |*raw, *dest| {
        if (raw[0] == 0) continue;
        const text = std.mem.sliceTo(raw, 0);
        if (text.len == raw.len) return false;
        const key = config.Hotkey.parse(text) orelse return false;
        const name = key.label(dest) orelse return false;
        if (key.key == 0) @memcpy(dest[0..name.len], name);
        dest[name.len] = 0;
    }
    state.session.temporary = pending;
    return true;
}

// The editor still needs its pin shortcut when the OS registrations are suspended.
pub export fn snip_core_pin_shortcut() callconv(.c) config.Hotkey {
    return if (core_state) |*state| state.session.pin_shortcut() else .{};
}

// The native scroll panel uses the same save command as the editor.
pub export fn snip_core_save_shortcut() callconv(.c) config.Hotkey {
    const state = &(core_state orelse return .{});
    return state.cfg.editor_keys[@backingInt(config.EditorAction.save) - 1];
}

// Global bindings are suspended while recording or using local overlay shortcuts.
pub export fn snip_core_hotkey(slot: u32) callconv(.c) config.Hotkey {
    const state = &(core_state orelse return .{});
    if (slot >= config.HOTKEY_COUNT or state.prefs.recording_hk_slot >= 0 or state.session.is_active()) return .{};
    if ((slot == 7 or slot == 8) and !state.session.has_ocr()) return .{};
    return config.Hotkey.parse(state.session.hotkey(slot)) orelse .{};
}

pub export fn snip_core_on_hotkey(slot: u32) callconv(.c) void {
    const state = &(core_state orelse return);
    if (slot >= config.HOTKEY_COUNT or state.session.is_active()) return;
    state.session.stream.push(.{ .kind = .hotkey, .detail = slot });
    switch (@as(config.HotkeySlot, @fromBackingInt(@intCast(slot)))) {
        .capture => snip_core_on_action(.capture),
        .copy_selection => {
            if (state.session.begin(false, false, false)) state.session.pending_action = .copy;
        },
        .pin, .quick_save, .save_window => {}, // Clipboard and desktop coordinates belong to the host.
        .toggle_pins => snip_core_on_action(.toggle_pins),
        .color_pick => snip_core_on_action(.color_pick),
        .record => {
            if (state.session.begin(false, false, false)) state.session.pending_action = .record;
        },
        .ocr => snip_core_on_action(.ocr_show),
        .ocr_copy => snip_core_on_action(.ocr_copy),
        .long_shot => snip_core_on_action(.long_capture),
    }
}

pub export fn snip_core_capture_gif() callconv(.c) void {
    const state = &(core_state orelse return);
    if (state.session.begin(false, false, false)) state.session.pending_action = .gif;
}

pub export fn snip_core_hotkey_label(slot: u32, out: *[32]u8) callconv(.c) void {
    out[0] = 0;
    const state = &(core_state orelse return);
    const value = state.session.hotkey(slot);
    if (value.len >= out.len or std.mem.eql(u8, value, "None")) return;
    @memcpy(out[0..value.len], value);
    out[value.len] = 0;
}

// Save through the normal naming rules without presenting the editor.
fn save_area(ctx: ?*anyopaque, _: i32, box: types.Rect, bgra: ?[*]const u32, png: ?[*]const u8, len: usize, _: types.CaptureAction, _: bool) callconv(.c) bool {
    const state = &(core_state orelse return true);
    const ok: *bool = @ptrCast(ctx orelse return true);
    const host = state.platform.context;
    if (state.cfg.hdr_output) {
        if (state.platform.hdr_output) |send| {
            if (png != null) {
                ok.* = send(host, png, len, 0, null, box.width(), box.height());
                return true;
            }
            _ = send(host, null, 0, 3, null, 0, 0);
        }
    }
    const write = state.platform.image_save_file orelse return true;
    ok.* = write(host, "", state.cfg.default_format, bgra orelse return true, box.width(), box.height(), box.width());
    return true;
}

pub export fn snip_core_quick_save_area(area: types.Rect) callconv(.c) bool {
    var saved = false;
    return snip_core_capture_to(false, &area, save_area, &saved) and saved;
}

// AppKit screens need an explicit display ID. Retina and non-Retina
// coordinates do not share a physical desktop origin.
pub export fn snip_core_quick_save_display(display_id: i32, area: ?*const types.Rect) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const session = &state.session;
    if (session.is_active()) return false;
    session.suppress_first_frame = true;
    const opened = session.begin(false, false, false);
    session.suppress_first_frame = false;
    if (!opened) return false;
    defer if (session.is_active()) session.cancel();
    for (session.displays.displays[0..@intCast(session.displays.count)], 0..) |d, i| {
        if (d.display_id != display_id) continue;
        const bounds = types.Rect{ .right = d.pixel_width, .bottom = d.pixel_height };
        session.selection = if (area) |box| bounds.intersect(box.*) else bounds;
        if (session.selection.is_empty()) return false;
        session.active_display = @intCast(i);
        return session.finish_quick_save();
    }
    return false;
}

pub export fn snip_core_hotkey_errors(unavailable: u32) callconv(.c) void {
    const state = &(core_state orelse return);
    state.prefs.unavailable_hotkeys = unavailable;
}

// A monitor change invalidates the textures and coordinates of an open session.
pub export fn snip_core_display_changed() callconv(.c) void {
    snip_core_cancel_capture();
}

pub export fn snip_core_cancel_capture() callconv(.c) void {
    const state = &(core_state orelse return);
    if (state.session.is_active()) state.session.cancel();
}

pub export fn snip_core_prefs_blur() callconv(.c) void {
    const state = &(core_state orelse return);
    if (state.prefs.editing_rate) {
        var changed = false;
        state.prefs.commit_rate(&state.cfg, &changed);
        if (changed) state.store();
    }
    state.prefs.blur();
}

// Return true when Dark Theme is currently configured.
pub export fn snip_core_is_dark_theme() callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.cfg.is_dark();
}

// Begin an incremental scrolling long-screenshot stitcher with the first frame.
pub export fn snip_core_stitch_begin(
    width: i32,
    height: i32,
    first_frame_bgra: ?[*]const u32,
    stride_pixels: i32,
) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const frame = first_frame_bgra orelse return false;
    if (width < 16 or height < 16 or stride_pixels < width) return false;

    if (state.active_stitcher) |*old| {
        old.deinit();
        state.active_stitcher = null;
    }
    var st = stitcher.Stitcher.init(std.heap.c_allocator, @intCast(width), @intCast(height)) catch return false;
    if (!st.feed_frame(frame, @intCast(stride_pixels))) {
        st.deinit();
        return false;
    }
    state.active_stitcher = st;
    return true;
}

// Feed a new scrolled frame into the stitcher and return total stitched height.
pub export fn snip_core_stitch_feed(frame_bgra: ?[*]const u32, stride_pixels: i32) callconv(.c) i32 {
    const state = &(core_state orelse return 0);
    state.session.stream.push(.{ .kind = .long_frame });
    const st = &(state.active_stitcher orelse return 0);
    const frame = frame_bgra orelse return @intCast(st.total_rows());
    if (stride_pixels < @as(i32, @intCast(st.width))) return @intCast(st.total_rows());
    _ = st.feed_frame(frame, @intCast(stride_pixels));
    return @intCast(st.total_rows());
}

// A disconnected display cannot deliver the rest of a pending frame.
pub export fn snip_core_stitch_detach() callconv(.c) void {
    const state = &(core_state orelse return);
    if (state.active_stitcher) |*st| st.partial = false;
}

// Keep geometry and hit testing identical across native long capture panels.
pub export fn snip_core_stitch_bar(bar: *toolbar.LongBar, x: i32, y: i32, pixels: ?[*]u32) callconv(.c) i32 {
    const state = &(core_state orelse return 0);
    const st = &(state.active_stitcher orelse return 0);
    bar.rows = @intCast(st.total_rows());
    bar.position = st.last_pos - st.top_row;
    bar.lost = st.lost;
    bar.full = st.full;
    bar.paint_revision = st.paint_revision;
    bar.partial = st.partial;
    const ocr = state.session.has_ocr();
    return bar.layout(x, y, pixels, &state.platform, state.cfg.is_dark(), snip_core_language(), ocr, @intCast(st.width), @intCast(st.height));
}

// Keep room for the controls and scale just the preview. The original rows
// remain available for full-resolution copy, save and pin after annotation.
pub export fn snip_core_stitch_source(width: i32, height: i32, view: *types.Rect, size: *types.Size) callconv(.c) ?[*]const u32 {
    const state = &(core_state orelse return null);
    const st = &(state.active_stitcher orelse return null);
    if (width < 16 or height < 16 or st.total_rows() == 0) return null;
    size.* = .{ .width = @intCast(st.width), .height = @intCast(st.total_rows()) };
    const fit = snip_core_pin_frame(.{ .right = size.width, .bottom = size.height }, width - @divTrunc(width, 10), height - @divTrunc(height, 5));
    const x = @divTrunc(width - fit.width(), 2);
    const y = @divTrunc(height - fit.height(), 2);
    view.* = .{ .left = x, .top = y, .right = x + fit.width(), .bottom = y + fit.height() };
    return st.result_pixels().ptr;
}

// A native save dialog can dispatch events. Take ownership before calling it
// and return the canvas to the controller if the user cancels.
pub export fn snip_core_stitch_finish(output_mode: i32, display_index: i32, frame: types.Rect) callconv(.c) bool {
    const state = &(core_state orelse return false);
    var st = state.active_stitcher orelse return false;
    // Keep sampling instead of reporting an older, shorter image as saved.
    if (st.partial) return false;
    state.active_stitcher = null;
    const ok = if (output_mode == 0 and state.session.scroll_reply != null)
        state.session.send_scroll(st.result_pixels(), @intCast(st.width), @intCast(st.total_rows()))
    else if (output_mode == 5)
        state.session.begin_pin_edit(frame)
    else
        export_stitch(state, &st, output_mode, display_index, frame);
    // Preserve the desktop origin but report the size of the stitched
    // output, including after entering the scaled long-image editor.
    if (ok) {
        if (state.session.scroll_reply) |*reply| {
            reply.region.right = reply.region.left + @as(i32, @intCast(st.width));
            reply.region.bottom = reply.region.top + @as(i32, @intCast(st.total_rows()));
        }
    }
    if (ok and output_mode == 5) {
        // Move the allocation, including its leading rows, without a second
        // full-sized bitmap. The stitcher's matching tables can go now.
        state.session.stitch_canvas = st.take_canvas();
    }
    if (ok and output_mode >= 0 and output_mode <= 2) {
        state.session.finish_scroll(switch (output_mode) {
            0 => .copy,
            1 => .save,
            else => .pin,
        });
    }
    if (ok or state.active_stitcher != null) {
        st.deinit();
    } else {
        state.active_stitcher = st;
    }
    return ok;
}

fn export_stitch(state: *CoreState, st: *const stitcher.Stitcher, output_mode: i32, display_index: i32, frame: types.Rect) bool {
    const px = st.result_pixels();
    const w: i32 = @intCast(st.width);
    const h: i32 = @intCast(st.total_rows());
    if (px.len == 0 or w <= 0 or h <= 0) return false;

    switch (output_mode) {
        0 => {
            if (state.platform.clipboard_write_image) |f| {
                if (!f(state.platform.context, px.ptr, w, h, w)) return false;
                if (state.cfg.also_save_on_copy) {
                    if (state.platform.image_save_file) |save| _ = save(state.platform.context, "", state.cfg.default_format, px.ptr, w, h, w);
                }
                return true;
            }
        },
        1 => {
            if (state.platform.image_save_dialog) |f| {
                return f(state.platform.context, "sniplite-long", px.ptr, w, h, w);
            }
        },
        2 => {
            if (state.platform.pin_create) |f| {
                const pin_h = @min(h, frame.height());
                const r = types.Rect{ .left = frame.left, .top = frame.top, .right = frame.left + w, .bottom = frame.top + pin_h };
                if (!f(state.platform.context, display_index, r, px.ptr, w, h, w)) return false;
                if (state.cfg.also_save_on_copy) {
                    if (state.platform.image_save_file) |save| _ = save(state.platform.context, "", state.cfg.default_format, px.ptr, w, h, w);
                }
                return true;
            }
        },
        3, 4 => {
            if (!state.session.has_ocr()) return false;
            return state.session.recognize_output(px.ptr, w, h, output_mode == 4, true);
        },
        else => {},
    }
    return false;
}

// A scrolling capture has no overlay, but uses the same exit policy.
pub export fn snip_core_stitch_can_leave(source: types.ExitSource) callconv(.c) bool {
    const state = &(core_state orelse return true);
    return state.active_stitcher == null or state.session.can_leave(source, false);
}

// Cancel and release active long-screenshot stitcher buffers.
pub export fn snip_core_stitch_cancel() callconv(.c) void {
    const state = &(core_state orelse return);
    if (state.session.stitch_canvas.len == 0) state.session.finish_scroll(.cancel);
    if (state.active_stitcher) |*st| {
        st.deinit();
        state.active_stitcher = null;
    }
}

pub export fn snip_core_ocr_state(status: c_int) callconv(.c) void {
    const state = &(core_state orelse return);
    state.prefs.ocr_state = status;
    state.session.set_ocr_installed(status == 1 or status == 4);
}

// Switch active page in the shared custom-drawn Preferences UI.
pub export fn snip_core_prefs_set_page(page_index: u32) callconv(.c) void {
    const state = &(core_state orelse return);
    state.prefs.set_page(page_index);
}

// Render the shared Preferences canvas; returns true while a 320ms ink ripple is animating.
pub export fn snip_core_prefs_render(
    out_bgra: ?[*]u32,
    width: i32,
    height: i32,
    scale: f32,
    now_ms: f64,
    pulse: ?*types.Rect,
) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const dst = out_bgra orelse return false;
    return state.prefs.render_frame(&state.cfg, &state.platform, dst, width, height, scale, now_ms, pulse);
}

pub export fn snip_core_prefs_cursor(x: i32, y: i32) callconv(.c) types.Cursor {
    const state = &(core_state orelse return .arrow);
    return state.prefs.cursor_at(x, y);
}

// Avoid redrawing an entire canvas for motion inside an unchanged hit target.
pub export fn snip_core_prefs_hover(x: i32, y: i32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const ui = &state.prefs;
    const id = ui.hovered_id;
    const help = ui.hovered_help_idx;
    const row = ui.hovered_combo_row;
    const scroll = ui.scroll_y;
    var changed = false;
    _ = ui.on_mouse(&state.cfg, .move, x, y, 0, 0, &changed);
    return id != ui.hovered_id or help != ui.hovered_help_idx or row != ui.hovered_combo_row or scroll != ui.scroll_y;
}

pub export fn snip_core_prefs_set_click_support(supported: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    state.prefs.click_effects_available = supported;
}

pub export fn snip_core_prefs_recording_key() callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.prefs.recording_hk_slot >= 0;
}

// Route pointer move/down/up/wheel into the shared Preferences UI; returns host action code.
pub export fn snip_core_prefs_mouse(
    kind: types.PointerKind,
    x: i32,
    y: i32,
    wheel_y: f32,
    now_ms: f64,
) callconv(.c) u32 {
    const state = &(core_state orelse return 0);
    var changed = false;
    const act = state.prefs.on_mouse(&state.cfg, kind, x, y, wheel_y, now_ms, &changed);
    if (changed) state.session.stream.push(.{ .kind = .preference });
    if (changed) {
        state.store();
    } else if (act == .open_ini_file and state.prefs.config_path[0] != 0) {
        // Validate through the host before handing a path to the editor.
        var doc: Document = .{};
        if (!doc.read(&state.platform)) return 0;
        defer doc.deinit();
        if (doc.bytes.len == 0 or std.mem.startsWith(u8, doc.bytes, "[sniplite-next]")) state.store();
    }
    return @backingInt(act);
}

// Route key press into the shared Preferences UI (hotkey recording / Esc).
pub export fn snip_core_prefs_key(key: u32, modifiers: u32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    var changed = false;
    const handled = state.prefs.on_key(&state.cfg, key, modifiers, &changed);
    if (changed) {
        state.session.stream.push(.{ .kind = .preference });
        state.store();
    }
    return handled;
}

// Return the pixel rect reserved for the native macOS permissions pane.
pub export fn snip_core_prefs_permission_rect() callconv(.c) types.Rect {
    const state = &(core_state orelse return .{});
    return state.prefs.permission_rect;
}

pub export fn snip_core_ocr_dismiss() callconv(.c) void {
    const state = &(core_state orelse return);
    state.session.dismiss_ocr(false);
}

pub export fn snip_core_ocr_copied() callconv(.c) void {
    const state = &(core_state orelse return);
    state.session.ocr_copied();
}

// Capture the anchor before an asynchronous copy releases the selection.
pub export fn snip_core_selection_center(out: *types.Point) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const s = &state.session;
    const r = s.selection;
    if (!s.is_active() or r.is_empty() or s.active_display < 0 or s.active_display >= s.displays.count) return false;
    const d = s.displays.displays[@intCast(s.active_display)].bounds;
    out.* = .{
        .x = d.left + r.left + @divTrunc(r.width(), 2),
        .y = d.top + r.top + @divTrunc(r.height(), 2),
    };
    return true;
}

pub export fn snip_core_ocr_pending() callconv(.c) bool {
    const state = &(core_state orelse return false);
    return state.session.ocr_busy;
}

// Convert tab-separated OCR output into a Markdown pipe table.
pub export fn snip_core_ocr_to_markdown(
    tsv_utf8: ?[*]const u8,
    tsv_len: usize,
    out_buf: ?[*]u8,
    out_cap: usize,
) callconv(.c) usize {
    const src = tsv_utf8 orelse return 0;
    const dst = out_buf orelse return 0;
    if (tsv_len == 0 or out_cap < 2) return 0;

    const md = ocr_table.format_markdown_from_tsv(std.heap.c_allocator, src[0..tsv_len]) catch return 0;
    defer std.heap.c_allocator.free(md);
    if (md.len >= out_cap) return 0;
    const n = md.len;
    @memcpy(dst[0..n], md);
    dst[n] = 0;
    return n;
}

// Render a scaled right-hand live stitched thumbnail strip (matching original demo-long.png).
pub export fn snip_core_stitch_preview(out_bgra: ?[*]u32, thumb_w: i32, thumb_h: i32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const st = &(state.active_stitcher orelse return false);
    const dst = out_bgra orelse return false;
    if (thumb_w <= 4 or thumb_h <= 4 or st.total_rows() == 0) return false;

    const tw_u: usize = @intCast(thumb_w);
    const th_u: usize = @intCast(thumb_h);
    const total_rows = st.total_rows();
    const px = st.result_pixels();

    // Fill dark backdrop (#2B2B2B matching demo-long.png).
    pixel.fill_solid_span(dst, tw_u * th_u, 0xFF2B2B2B);

    // Scale stitched width -> thumb_w while preserving aspect ratio (or fit to thumb_h).
    const scaled_h = @min(th_u, @max(@as(usize, 1), (total_rows * tw_u) / @max(st.width, 1)));
    const scale_y = if (total_rows > scaled_h)
        @as(f32, @floatFromInt(total_rows)) / @as(f32, @floatFromInt(scaled_h))
    else
        1.0;

    for (0..scaled_h) |ty| {
        const sy = @min(total_rows - 1, @as(usize, @intFromFloat(@as(f32, @floatFromInt(ty)) * scale_y)));
        const src_row = px[sy * st.width ..];
        const dst_row = dst + ty * tw_u;
        for (0..tw_u) |tx| {
            const sx = (tx * st.width) / tw_u;
            dst_row[tx] = src_row[sx] | 0xFF000000;
        }
    }

    // Highlight current active viewport band with crisp #1A8CFF border (exact demo-long.png look).
    const vp_top_rel: usize = @intCast(@max(0, st.last_pos - st.top_row));
    const vp_y0: i32 = @intCast(@min(scaled_h -| 1, @as(usize, @intFromFloat(@as(f32, @floatFromInt(vp_top_rel)) / scale_y))));
    const vp_y1: i32 = @intCast(@min(scaled_h, @as(usize, @intFromFloat(@as(f32, @floatFromInt(vp_top_rel + st.height)) / scale_y))));
    const surf = draw.Surface{ .pixels = dst, .stride = thumb_w, .clip = .{ .left = 0, .top = 0, .right = thumb_w, .bottom = thumb_h } };
    if (vp_y1 > vp_y0 + 2) {
        draw.draw_frame(&surf, .{ .left = 0, .top = vp_y0, .right = thumb_w, .bottom = vp_y1 }, 2, 0x1A8CFF, 255);
    }
    return true;
}

// Begin streaming animated GIF89a recording.
pub export fn snip_core_rec_begin(width: i32, height: i32, fps: i32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    if (width <= 0 or height <= 0 or width > 4096 or height > 4096) return false;
    if (state.active_gif) |*old| {
        old.deinit();
        state.active_gif = null;
    }
    state.gif_delay_offset = 0;
    state.active_gif = gif_enc.GifEncoder.init(std.heap.c_allocator, @intCast(width), @intCast(height), @intCast(@max(fps, 5))) catch return false;
    return true;
}

// Append one captured BGRA frame into the active GIF89a recording.
pub export fn snip_core_rec_feed(frame_bgra: ?[*]const u32, stride_pixels: i32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const enc = &(state.active_gif orelse return false);
    const frame = frame_bgra orelse return false;
    if (stride_pixels < enc.width) return false;
    const start = enc.out.items.len;
    enc.add_frame(frame, @intCast(stride_pixels)) catch {
        enc.out.shrinkRetainingCapacity(start);
        return false;
    };
    state.gif_delay_offset = start + 4;
    return true;
}

// ScreenCaptureKit skips idle frames. Extend the preceding GIF frame instead
// of re-encoding repeated pixels while the desktop is stationary.
pub export fn snip_core_rec_delay(delay_cs: u32) callconv(.c) void {
    const state = &(core_state orelse return);
    const enc = &(state.active_gif orelse return);
    const offset = state.gif_delay_offset;
    if (offset == 0 or offset + 2 > enc.out.items.len) return;
    const delay: u16 = @intCast(std.math.clamp(delay_cs, 2, 65535));
    std.mem.writeInt(u16, enc.out.items[offset..][0..2], delay, .little);
}

// Write completed frames only after their on-screen duration is known. Reuse
// the frame buffer so memory stays bounded even for long recordings.
pub export fn snip_core_rec_flush(stream: ?*anyopaque, final: bool) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const enc = &(state.active_gif orelse return false);
    defer if (final) snip_core_rec_cancel();
    const fp = stream orelse return false;
    const bytes = if (final) enc.finish() catch return false else enc.out.items;
    if (c_file.fwrite(bytes.ptr, 1, bytes.len, fp) != bytes.len) return false;
    enc.out.clearRetainingCapacity();
    state.gif_delay_offset = 0;
    return true;
}

// Finalize an in-memory GIF89a stream and write it to path_utf8.
pub export fn snip_core_rec_finish_file(path_utf8: ?[*:0]const u8) callconv(.c) bool {
    const path = path_utf8 orelse return false;
    if (core_state == null or core_state.?.active_gif == null) return false;
    const fp = c_file.open(path, "wb") orelse {
        snip_core_rec_cancel();
        return false;
    };
    const ok = snip_core_rec_flush(fp, true);
    return c_file.fclose(fp) == 0 and ok;
}

// Discard active GIF89a recording buffers.
pub export fn snip_core_rec_cancel() callconv(.c) void {
    const state = &(core_state orelse return);
    if (state.active_gif) |*enc| {
        enc.deinit();
        state.active_gif = null;
    }
}

comptime {
    _ = events;
    _ = types;
    _ = cpu;
    _ = pixel;
    _ = pin;
    _ = draw;
    _ = annotation;
    _ = stitcher;
    _ = config;
    _ = prefs_ui;
    _ = ocr_table;
    _ = gif_enc;
    _ = rotation;
    _ = hdr_png;
}

// Share recording controls across native window hosts.
// User bindings take precedence over the temporary recording shortcut.
pub export fn snip_core_record_pause_available(bindings: *const [config.HOTKEY_COUNT]config.Hotkey) callconv(.c) bool {
    if (snip_core_prefs_recording_key()) return false;
    for (bindings) |key| {
        if (key.key == 'P' and key.modifiers == (types.MOD_CTRL | types.MOD_SHIFT)) return false;
    }
    return true;
}

pub export fn snip_core_record_init(bar: *record_ui.Bar, as_gif: bool) callconv(.c) void {
    const state = &(core_state orelse return);
    record_ui.init(bar, &state.cfg, as_gif, state.prefs.click_effects_available);
}

pub export fn snip_core_record_size(bar: *const record_ui.Bar, scale: f32) callconv(.c) types.Size {
    return .{ .width = snip_core_record_bar(bar, scale, -1, -1, null), .height = bar.total_height(scale) };
}

pub export fn snip_core_record_bar(bar: *const record_ui.Bar, scale: f32, x: i32, y: i32, pixels: ?[*]u32) callconv(.c) i32 {
    const state = &(core_state orelse return 0);
    return bar.layout(scale, x, y, pixels, &state.platform, &state.cfg, state.prefs.click_effects_available, null);
}

pub export fn snip_core_record_action(bar: *record_ui.Bar, control: i32, counting: bool) callconv(.c) bool {
    const state = &(core_state orelse return false);
    return record_ui.apply(bar, control, counting, state.prefs.click_effects_available, &state.session.stream);
}

pub export fn snip_core_record_hint(bar: *const record_ui.Bar, scale: f32, shortcut: bool, center: *i32) callconv(.c) ?[*:0]const u8 {
    const state = &(core_state orelse return null);
    var hint = record_ui.Bar.Hint{ .shortcut = shortcut };
    _ = bar.layout(scale, -1, -1, null, &state.platform, &state.cfg, state.prefs.click_effects_available, &hint);
    center.* = hint.center;
    return hint.text;
}

pub export fn snip_core_record_remember(bar: *const record_ui.Bar) callconv(.c) void {
    const state = &(core_state orelse return);
    if (record_ui.remember(&state.cfg, bar, state.prefs.click_effects_available)) state.store();
}

// A host drains metadata on its own schedule. Images require a separate,
// session-bound request and are never queued with the input stream.
pub export fn snip_core_subscribe(version: u32, mask: u32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    if (version != 1) return false;
    state.session.stream.subscribe(mask);
    return true;
}

pub export fn snip_core_poll(out: ?*events.Event) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const dst = out orelse return false;
    dst.* = state.session.stream.poll() orelse return false;
    return true;
}

pub export fn snip_core_revision(session: u64) callconv(.c) u64 {
    const state = &(core_state orelse return 0);
    const s = &state.session;
    return if (s.settled(session)) s.revision else 0;
}

pub export fn snip_core_snapshot(session: u64, expected: types.Rect, pixels: ?[*]u32, capacity: usize) callconv(.c) bool {
    const state = &(core_state orelse return false);
    const dst = pixels orelse return false;
    const s = &state.session;
    if (!s.settled(session) or !expected.equals(s.selection)) return false;
    const needed = @as(usize, @intCast(expected.width())) * @as(usize, @intCast(expected.height()));
    if (needed == 0 or capacity < needed) return false;
    // A snapshot follows the requested display bounds, even on a zoomed pin.
    return s.compose(false, dst[0..needed]) != null;
}

// An asynchronous command must still refer to the image the worker saw.
pub export fn snip_core_invoke_at(session: u64, revision: u64, button: u32) callconv(.c) bool {
    if (revision == 0 or snip_core_revision(session) != revision) return false;
    return snip_core_invoke(session, button);
}

pub export fn snip_core_invoke(session: u64, button: u32) callconv(.c) bool {
    const state = &(core_state orelse return false);
    if (!state.session.settled(session) or button == 0 or button > @backingInt(toolbar.ToolbarButtonId.action_ok)) return false;
    const id: toolbar.ToolbarButtonId = @fromBackingInt(@intCast(button));
    if (!state.session.accepts(id)) return false;
    state.session.trigger_toolbar_button(id);
    if (state.session.is_active()) state.session.flush_layers() else if (state.cfg.tool_settings_changed(&state.baseline.tools())) state.store();
    return true;
}

//
// types.zig
//
// C-ABI compatible types shared between the Zig core and OS platform backends.
//

const std = @import("std");

pub const CaptureAction = enum(u32) { cancel, copy, pin, save, text, view, failure };

pub const MAX_DISPLAYS = 16;
pub const MAX_SNAP_RECTS = 64;
pub const PALETTE_SIZE = 8;

// Integer 2D point in physical display pixels.
pub const Point = extern struct {
    x: i32 = 0,
    y: i32 = 0,
};

// Integer 2D extent in physical display pixels.
pub const Size = extern struct {
    width: i32 = 0,
    height: i32 = 0,
};

// Half-open integer rectangle [left, right) x [top, bottom) in physical pixels.
pub const Rect = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    // Return true when the rectangle has zero or negative area.
    pub inline fn is_empty(self: Rect) bool {
        return self.right <= self.left or self.bottom <= self.top;
    }

    // Return the width in pixels (clamped at zero).
    pub inline fn width(self: Rect) i32 {
        return if (self.right > self.left) self.right - self.left else 0;
    }

    // Return the height in pixels (clamped at zero).
    pub inline fn height(self: Rect) i32 {
        return if (self.bottom > self.top) self.bottom - self.top else 0;
    }

    // Return true if (x, y) lies inside the half-open rectangle.
    pub inline fn contains(self: Rect, x: i32, y: i32) bool {
        return x >= self.left and x < self.right and y >= self.top and y < self.bottom;
    }

    // Return the intersection of two rectangles.
    pub fn intersect(a: Rect, b: Rect) Rect {
        return .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
    }

    // Return the bounding union of two rectangles, ignoring empty inputs.
    pub fn unite(a: Rect, b: Rect) Rect {
        if (a.is_empty()) return b;
        if (b.is_empty()) return a;
        return .{
            .left = @min(a.left, b.left),
            .top = @min(a.top, b.top),
            .right = @max(a.right, b.right),
            .bottom = @max(a.bottom, b.bottom),
        };
    }

    // Expand or shrink all four edges by delta pixels.
    pub inline fn inflate(self: Rect, delta: i32) Rect {
        return .{
            .left = self.left - delta,
            .top = self.top - delta,
            .right = self.right + delta,
            .bottom = self.bottom + delta,
        };
    }

    // Build a normalized half-open rectangle from two corner points.
    pub fn from_corners(a: Point, b: Point) Rect {
        return .{
            .left = @min(a.x, b.x),
            .top = @min(a.y, b.y),
            .right = @max(a.x, b.x) + 1,
            .bottom = @max(a.y, b.y) + 1,
        };
    }

    // Return true when two rectangles have identical coordinates.
    pub inline fn equals(a: Rect, b: Rect) bool {
        return a.left == b.left and a.top == b.top and a.right == b.right and a.bottom == b.bottom;
    }
};

// Captured display descriptor matching snip_display_t in snip_types.h.
pub const Display = extern struct {
    display_id: i32 = 0,
    bounds: Rect = .{},
    scale_factor: f32 = 1.0,
    pixel_width: i32 = 0,
    pixel_height: i32 = 0,
    stride_pixels: i32 = 0,
    pixels_bgra: ?[*]const u32 = null,
    native_texture: ?*anyopaque = null,
    is_hdr: bool = false,
    // Optional top-down linear scRGB, RGBA binary16, 1.0 = 80 nits.
    hdr_rgba16f: ?[*]const u16 = null,
    hdr_stride_pixels: i32 = 0,
};

// Snapshot of active displays for a capture session.
pub const DisplayList = extern struct {
    count: i32 = 0,
    displays: [MAX_DISPLAYS]Display = @splat(.{}),
    cursor: Point = .{},
    has_cursor: bool = false,
    // Unscaled BGRA for a zoomed pin, valid until capture_end.
    pin_pixels: ?[*]const u32 = null,
    pin_size: Size = .{},
};

// Global hotkey actions dispatched from platform to core.
pub const Action = enum(c_int) {
    capture = 0,
    quick_capture = 1,
    pin_clipboard = 2,
    toggle_pins = 3,
    color_pick = 4,
    long_capture = 5,
    ocr_show = 6,
    ocr_copy = 7,
    open_settings = 8,
    quit = 9,
};

// Semantic roles of retained compositor layers.
pub const LayerKind = enum(c_int) {
    background = 0,
    dim_top = 1,
    dim_bottom = 2,
    dim_left = 3,
    dim_right = 4,
    canvas = 5,
    frame_top = 6,
    frame_bottom = 7,
    frame_left = 8,
    frame_right = 9,
    handles = 10,
    handle_top = 11,
    handle_tr = 12,
    handle_left = 13,
    handle_right = 14,
    handle_bl = 15,
    handle_bottom = 16,
    handle_br = 17,
    toolbar = 18,
    propbar = 19,
    magnifier = 20,
    size_badge = 21,
    tooltip = 22,
    direction = 23,
    popup = 24,
    count = 25,
};

pub const LayerHandle = u64;

// Cursor intent in client coordinates, shared by the native hosts.
pub const Cursor = enum(c_int) {
    arrow,
    hand,
    text,
    help,
    cross,
    move,
    resize_we,
    resize_nwse,
    resize_ns,
    resize_nesw,
    rotate,
    marker,
    picker,
};

// Pointer event kinds.
pub const PointerKind = enum(c_int) {
    move = 0,
    down = 1,
    up = 2,
    double_click = 3,
    wheel = 4,
};

// Mouse button identifiers.
pub const Button = enum(c_int) {
    none = 0,
    left = 1,
    right = 2,
    middle = 3,
};

// Keyboard modifier bitmask constants.
pub const MOD_NONE: u32 = 0;
pub const MOD_SHIFT: u32 = 1 << 0;
pub const MOD_CTRL: u32 = 1 << 1;
pub const MOD_ALT: u32 = 1 << 2;
pub const MOD_SUPER: u32 = 1 << 3;

// Normalized pointer event in display-local physical pixel coordinates.
pub const PointerEvent = extern struct {
    display_index: i32 = 0,
    kind: PointerKind = .move,
    button: Button = .none,
    x: i32 = 0,
    y: i32 = 0,
    wheel_delta_y: f32 = 0.0,
    modifiers: u32 = 0,
};

// Normalized key codes independent of OS virtual key tables.
pub const KeyCode = enum(c_int) {
    unknown = 0,
    escape = 1,
    enter = 2,
    backspace = 3,
    delete = 4,
    tab = 5,
    left = 6,
    right = 7,
    up = 8,
    down = 9,
    a = 10,
    c = 11,
    l = 12,
    o = 13,
    s = 14,
    t = 15,
    w = 16,
    y = 17,
    z = 18,
    d = 19,
    num_1 = 20,
    num_2 = 21,
    num_3 = 22,
    num_4 = 23,
    num_5 = 24,
    num_6 = 25,
    num_7 = 26,
    num_8 = 27,
    num_9 = 28,
    r = 29,
    g = 30,
};

// Normalized keyboard event sent to core.
pub const KeyEvent = extern struct {
    display_index: i32 = 0,
    key: KeyCode = .unknown,
    modifiers: u32 = 0,
    is_down: bool = false,
    virtual_key: u32 = 0,
};

// Image file encoding formats.
pub const ImageFormat = enum(c_int) {
    png = 0,
    jpeg = 1,
    bmp = 2,
};

// Font descriptor for native OS text measurement and rasterization.
pub const Font = extern struct {
    pixel_size: f32 = 14.0,
    bold: bool = false,
    monospace: bool = false,
    italic: bool = false,
    family: ?[*:0]const u8 = null,
};

// Platform visibility flags for declarative preference items.
pub const PLAT_WINDOWS: u32 = 1 << 0;
pub const PLAT_MACOS: u32 = 1 << 1;
pub const PLAT_LINUX: u32 = 1 << 2;
pub const PLAT_ALL: u32 = PLAT_WINDOWS | PLAT_MACOS | PLAT_LINUX;

// Control types in declarative preferences pages.
pub const PrefKind = enum(c_int) {
    section = 0,
    toggle = 1,
    choice = 2,
    hotkey = 3,
    action = 4,
    path = 5,
};

// One declarative row inside a preferences page.
pub const PrefItem = extern struct {
    item_id: u32 = 0,
    page_index: u32 = 0,
    kind: PrefKind = .section,
    platform_mask: u32 = PLAT_ALL,
    label_utf8: [*:0]const u8 = "",
    hint_utf8: [*:0]const u8 = "",
    int_value: i32 = 0,
    bool_value: bool = false,
    text_value: [*:0]const u8 = "",
};

// Declarative preferences schema passed to OS settings windows.
pub const PrefSchema = extern struct {
    page_count: u32 = 0,
    page_titles_utf8: [*]const [*:0]const u8,
    item_count: u32 = 0,
    items: [*]const PrefItem,
};

pub const SnapCallback = *const fn (
    display_index: i32,
    rects: [*]const Rect,
    rect_count: i32,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const OcrCallback = *const fn (
    text_utf8: [*]const u8,
    text_len: usize,
    ok: bool,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const ExitSource = enum(c_int) { esc, right, close };

// Virtual table matching snip_platform_t in snip_platform.h.
pub const Platform = extern struct {
    context: ?*anyopaque = null,

    now_ms: ?*const fn (ctx: ?*anyopaque) callconv(.c) f64 = null,

    capture_begin: ?*const fn (ctx: ?*anyopaque, out_displays: *DisplayList) callconv(.c) bool = null,
    capture_map_cpu: ?*const fn (ctx: ?*anyopaque, display_index: i32, display: *Display) callconv(.c) bool = null,
    capture_end: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    snap_query_async: ?*const fn (
        ctx: ?*anyopaque,
        display_index: i32,
        point: Point,
        callback: SnapCallback,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    layer_get: ?*const fn (ctx: ?*anyopaque, display_index: i32, kind: LayerKind) callconv(.c) LayerHandle = null,
    layer_bind_texture: ?*const fn (
        ctx: ?*anyopaque,
        layer: LayerHandle,
        native_texture: ?*anyopaque,
        width: i32,
        height: i32,
    ) callconv(.c) void = null,
    layer_set_solid: ?*const fn (ctx: ?*anyopaque, layer: LayerHandle, premul_bgra: u32) callconv(.c) void = null,
    layer_upload_dirty: ?*const fn (
        ctx: ?*anyopaque,
        layer: LayerHandle,
        dirty_rect: Rect,
        pixels_bgra: [*]const u32,
        full_width: i32,
        full_height: i32,
        stride_pixels: i32,
    ) callconv(.c) void = null,
    layer_set_box: ?*const fn (
        ctx: ?*anyopaque,
        layer: LayerHandle,
        frame: Rect,
        opacity: u8,
        visible: bool,
    ) callconv(.c) void = null,
    layer_commit: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    text_measure: ?*const fn (
        ctx: ?*anyopaque,
        font: *const Font,
        text_utf8: [*]const u8,
        text_len: usize,
    ) callconv(.c) Size = null,
    text_rasterize: ?*const fn (
        ctx: ?*anyopaque,
        font: *const Font,
        text_utf8: [*]const u8,
        text_len: usize,
        alpha_buf: [*]u8,
        width: i32,
        height: i32,
        stride_bytes: i32,
    ) callconv(.c) void = null,
    text_rasterize_bgra: ?*const fn (
        ctx: ?*anyopaque,
        font: *const Font,
        text_utf8: [*]const u8,
        text_len: usize,
        bg_rgb: u32,
        fg_rgb: u32,
        buf: [*]u8,
        width: i32,
        height: i32,
        stride_bytes: i32,
    ) callconv(.c) bool = null,
    ime_set_caret: ?*const fn (ctx: ?*anyopaque, display_index: i32, caret_rect: Rect) callconv(.c) void = null,

    clipboard_write_image: ?*const fn (
        ctx: ?*anyopaque,
        pixels_bgra: [*]const u32,
        width: i32,
        height: i32,
        stride_pixels: i32,
    ) callconv(.c) bool = null,
    clipboard_write_text: ?*const fn (ctx: ?*anyopaque, text_utf8: [*]const u8, text_len: usize) callconv(.c) bool = null,

    image_save_file: ?*const fn (
        ctx: ?*anyopaque,
        path_utf8: [*:0]const u8,
        format: ImageFormat,
        pixels_bgra: [*]const u32,
        width: i32,
        height: i32,
        stride_pixels: i32,
    ) callconv(.c) bool = null,
    image_save_dialog: ?*const fn (
        ctx: ?*anyopaque,
        default_name_utf8: [*:0]const u8,
        pixels_bgra: [*]const u32,
        width: i32,
        height: i32,
        stride_pixels: i32,
    ) callconv(.c) bool = null,

    pin_create: ?*const fn (
        ctx: ?*anyopaque,
        display_index: i32,
        frame: Rect,
        pixels_bgra: [*]const u32,
        width: i32,
        height: i32,
        stride_pixels: i32,
    ) callconv(.c) bool = null,
    pin_toggle_all: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    ocr_recognize_async: ?*const fn (
        ctx: ?*anyopaque,
        pixels_bgra: [*]const u32,
        width: i32,
        height: i32,
        stride_pixels: i32,
        callback: OcrCallback,
        user_data: ?*anyopaque,
    ) callconv(.c) bool = null,

    settings_show: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    config_path: ?*const fn (ctx: ?*anyopaque, out_path: [*]u8, out_cap: usize) callconv(.c) usize = null,
    config_read: ?*const fn (path: [*:0]const u8, size: *usize) callconv(.c) ?[*]u8 = null,
    config_replace: ?*const fn (path: [*:0]const u8, utf8: [*]const u8, size: usize) callconv(.c) bool = null,
    request_quit: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    ocr_show_result: ?*const fn (ctx: ?*anyopaque, text_utf8: [*]const u8, text_len: usize) callconv(.c) void = null,
    ocr_panel: ?*const fn (ctx: ?*anyopaque, display: i32, region: Rect, text: ?[*]const u8, len: usize) callconv(.c) void = null,
    long_capture_start: ?*const fn (ctx: ?*anyopaque, display_index: i32, region: Rect) callconv(.c) bool = null,
    record_start: ?*const fn (ctx: ?*anyopaque, display_index: i32, region: Rect, as_gif: bool) callconv(.c) void = null,
    choose_color: ?*const fn (ctx: ?*anyopaque, rgb: *u32) callconv(.c) bool = null,
    list_fonts: ?*const fn (add: *const fn (?*anyopaque, [*:0]const u8) callconv(.c) void, user: ?*anyopaque) callconv(.c) void = null,
    confirm_exit: ?*const fn (ctx: ?*anyopaque, source: ExitSource, editing: bool) callconv(.c) bool = null,
    hdr_output: ?*const fn (
        ctx: ?*anyopaque,
        png: ?[*]const u8,
        length: usize,
        mode: i32,
        bgra: ?[*]const u32,
        width: i32,
        height: i32,
    ) callconv(.c) bool = null,
    picker_sample: ?*const fn (ctx: ?*anyopaque, display: i32, rect: Rect, pixels: [*]u32) callconv(.c) bool = null,
    tooltip_timer: ?*const fn (ctx: ?*anyopaque, delay_ms: u32) callconv(.c) void = null,
    save_panel: ?*const fn (ctx: ?*anyopaque, opening: bool) callconv(.c) void = null,
    nudge_cursor: ?*const fn (ctx: ?*anyopaque, display: i32, dx: i32, dy: i32) callconv(.c) void = null,
    record_state: ?*const fn () callconv(.c) c_int = null,
    pin_move_editor: ?*const fn (ctx: ?*anyopaque, dx: i32, dy: i32) callconv(.c) bool = null,

    capture_read: ?*const fn (ctx: ?*anyopaque, display: i32, rect: Rect, pixels: [*]u32) callconv(.c) bool = null,

    pub fn can_record(self: *const Platform) bool {
        if (self.record_start == null) return false;
        return if (self.record_state) |state| state() == 0 else true;
    }
};

comptime {
    if (@sizeOf(Rect) != 16) @compileError("Rect must be 16 bytes for SIMD alignment");
    if (@sizeOf(Point) != 8) @compileError("Point must be 8 bytes");
}

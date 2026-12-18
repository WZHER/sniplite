//
// config.zig
//
// Complete INI configuration model matching original sniplite's config.h.
//

const std = @import("std");
const types = @import("types.zig");
const annotation = @import("annotation.zig");
const ini_file = @import("ini.zig");

pub const version = "2.0";
pub const product = "sniplite " ++ version;

pub const Language = enum(i32) {
    system = 0,
    en = 1,
    zh_cn = 2,
    zh_tw = 3,
    ja = 4,
    ko = 5,
    fr = 6,
    de = 7,
    es = 8,
};

pub const Theme = enum(i32) {
    auto = 0,
    light = 1,
    dark = 2,
};

pub const DetectMode = enum(i32) {
    controls = 0,
    windows = 1,
    elements = 2,
};

pub const ExitAskMode = enum(i32) {
    never = 0,
    esc_only = 1,
    right_only = 2,
    both = 3,
};

pub const RecFormat = enum(i32) {
    mp4 = 0,
    gif = 1,
    wmv = 2,
};

pub const RecQuality = enum(i32) {
    auto = 0,
    small = 1,
    high = 2,
    custom = 3,
};

// Preserve the original four INI indices while listing all rates in order.
pub const RECORD_FPS = [_]i32{ 10, 15, 24, 25, 30, 50, 60 };
pub const FPS_IDS = [_]u8{ 4, 0, 1, 5, 2, 6, 3 };

pub const HOTKEY_COUNT = 11;
pub const TemporaryKeys = [HOTKEY_COUNT][32]u8;

pub const HotkeySlot = enum(usize) {
    capture = 0,
    copy_selection = 1,
    quick_save = 2,
    pin = 3,
    toggle_pins = 4,
    color_pick = 5,
    record = 6,
    ocr = 7,
    ocr_copy = 8,
    long_shot = 9,
    save_window = 10,
};

pub const DEFAULT_HOTKEYS: [HOTKEY_COUNT][]const u8 = .{
    "F1",
    "None",
    "Shift+F1",
    "F3",
    "Shift+F3",
    "None",
    "None",
    "F4",
    "Shift+F4",
    "None",
    "None",
};

// The first spelling of each virtual key is the one written by sniplite.
pub const Hotkey = extern struct {
    key: u32 = 0,
    modifiers: u32 = 0,

    const names = [_][]const u8{ "Ctrl", "Alt", "Shift", "Cmd" };
    const masks = [_]u32{ types.MOD_CTRL, types.MOD_ALT, types.MOD_SHIFT, types.MOD_SUPER };
    const special = [_]struct { []const u8, u8 }{
        .{ "PrtSc", 44 },    .{ "PrintScreen", 44 }, .{ "Print", 44 },
        .{ "Insert", 45 },   .{ "Ins", 45 },         .{ "Delete", 46 },
        .{ "Del", 46 },      .{ "Home", 36 },        .{ "End", 35 },
        .{ "PgUp", 33 },     .{ "PageUp", 33 },      .{ "PgDn", 34 },
        .{ "PageDown", 34 }, .{ "Pause", 19 },       .{ "ScrollLock", 145 },
        .{ "Space", 32 },    .{ "Tab", 9 },          .{ "`", 192 },
        .{ "Up", 38 },       .{ "Down", 40 },        .{ "Left", 37 },
        .{ "Right", 39 },
    };

    pub fn parse(text: []const u8) ?Hotkey {
        if (text.len == 0 or std.ascii.eqlIgnoreCase(text, "None") or std.ascii.eqlIgnoreCase(text, "off")) return .{};
        var hk: Hotkey = .{};
        var keys = std.mem.splitScalar(u8, text, '+');
        while (keys.next()) |part| {
            if (hk.key != 0) return null;
            const key = std.mem.trim(u8, part, " \t");
            if (key.len == 1 and std.ascii.isAlphanumeric(key[0])) {
                hk.key = std.ascii.toUpper(key[0]);
            } else if (key.len == 4 and std.ascii.eqlIgnoreCase(key[0..3], "Num") and std.ascii.isDigit(key[3])) {
                hk.key = 0x60 + (key[3] - '0');
            } else if (key.len >= 2 and std.ascii.toUpper(key[0]) == 'F') {
                const number = std.fmt.parseInt(u32, key[1..], 10) catch return null;
                if (number < 1 or number > 24) return null;
                hk.key = 0x6F + number;
            } else {
                for (special) |pair| {
                    if (std.ascii.eqlIgnoreCase(pair[0], key)) {
                        hk.key = pair[1];
                        break;
                    }
                } else for (names, masks) |name, mask| {
                    if (std.ascii.eqlIgnoreCase(name, key) or
                        (mask == types.MOD_SUPER and std.ascii.eqlIgnoreCase(key, "Win")) or
                        (mask == types.MOD_CTRL and std.ascii.eqlIgnoreCase(key, "Control")))
                    {
                        if (hk.modifiers & mask != 0) return null;
                        hk.modifiers |= mask;
                        break;
                    }
                } else return null;
            }
        }
        if (hk.key == 0) return null;
        return hk;
    }

    // Match the 1.x recorder. Do not grab everyday typing in other apps.
    // Explicit INI and command line bindings keep their existing semantics.
    pub fn record_global(self: Hotkey, buf: *[32]u8) ?[]const u8 {
        if (self.modifiers == types.MOD_NONE) switch (self.key) {
            0x70...0x87, 0x60...0x69 => {}, // F1–F24 and the numeric keypad
            19, 44, 145, 192 => {}, // Pause, Print Screen, Scroll Lock, backtick
            33...36, 45, 46 => {}, // Page Up/Down, End, Home, Insert, Delete
            else => return null,
        };
        return self.label(buf);
    }

    pub fn label(self: Hotkey, buf: *[32]u8) ?[]const u8 {
        if (self.key == 0) return "None";
        var n: usize = 0;
        for (names, masks) |name, mask| {
            if (self.modifiers & mask == 0) continue;
            @memcpy(buf[n..][0..name.len], name);
            n += name.len;
            buf[n] = '+';
            n += 1;
        }
        switch (self.key) {
            'A'...'Z', '0'...'9' => {
                buf[n] = @intCast(self.key);
                n += 1;
            },
            0x60...0x69 => {
                @memcpy(buf[n..][0..3], "Num");
                buf[n + 3] = @intCast(self.key - 0x60 + '0');
                n += 4;
            },
            0x70...0x87 => n += (std.fmt.bufPrint(buf[n..], "F{d}", .{self.key - 0x6F}) catch unreachable).len,
            else => for (special) |pair| {
                if (self.key == pair[1]) {
                    @memcpy(buf[n..][0..pair[0].len], pair[0]);
                    n += pair[0].len;
                    break;
                }
            } else return null,
        }
        return buf[0..n];
    }
};

// Global hotkeys and in-editor bindings live in separate namespaces.
pub const EditorAction = enum(u8) {
    none,
    copy,
    save,
    pin,
    ocr,
    ocr_copy,
    long,
    record,
    gif,
    size,
    undo,
    redo,
    all,
    rect,
    ellipse,
    line,
    arrow,
    pen,
    marker,
    mosaic,
    text,
    number,
    spot,
    lens,
    color,
};

pub const EDITOR_NAMES = [_][]const u8{
    "copy", "save",    "pin",  "ocr",   "ocr_copy", "scroll", "record", "gif",  "size",   "undo",      "redo",    "monitor",
    "rect", "ellipse", "line", "arrow", "pen",      "marker", "mosaic", "text", "number", "spotlight", "magnify", "color",
};
pub const EDITOR_COUNT = EDITOR_NAMES.len;

fn ctrl(key: u32) Hotkey {
    return .{ .key = key, .modifiers = types.MOD_CTRL };
}

fn ctrl_shift(key: u32) Hotkey {
    return .{ .key = key, .modifiers = types.MOD_CTRL | types.MOD_SHIFT };
}

pub const DEFAULT_EDITOR_KEYS = [EDITOR_COUNT]Hotkey{
    ctrl('C'),       ctrl('S'),       ctrl('T'), ctrl('O'), ctrl_shift('C'), ctrl('L'),
    ctrl_shift('R'), ctrl_shift('G'), ctrl('R'), ctrl('Z'), ctrl('Y'),       ctrl('A'),
    ctrl('1'),       ctrl('2'),       ctrl('3'), ctrl('4'), ctrl('5'),       ctrl('6'),
    ctrl('7'),       ctrl('8'),       ctrl('9'), .{},       .{},             .{ .key = 'C' },
};

// Keep navigation, IME input and window commands out of the editable set.
pub fn editor_key(key: u32, mods: u32) ?Hotkey {
    var hk = Hotkey{ .key = key, .modifiers = mods };
    if (key == 0 and mods == 0) return hk;
    if (mods & types.MOD_SUPER != 0) {
        if (@import("builtin").os.tag != .macos or mods & types.MOD_CTRL != 0) return null;
        hk.modifiers = (mods & ~types.MOD_SUPER) | types.MOD_CTRL;
    }
    if (key == 0x79 or (key == 0x73 and mods & types.MOD_ALT != 0)) return null;
    if (key >= 0x70 and key <= 0x87) return hk;
    if (key > 127 or !std.ascii.isAlphanumeric(@intCast(key))) return null;
    if (hk.modifiers & (types.MOD_CTRL | types.MOD_ALT) != 0) return hk;
    if (mods != 0 or key < 'A' or key > 'Z') return null;
    return switch (key) {
        'W', 'A', 'S', 'D' => null,
        else => hk,
    };
}

// Internal commands and tests use the normalized key enum without a physical key.
fn synthetic_key(code: types.KeyCode) u32 {
    return switch (code) {
        .a => 'A',
        .c => 'C',
        .d => 'D',
        .g => 'G',
        .l => 'L',
        .o => 'O',
        .r => 'R',
        .s => 'S',
        .t => 'T',
        .w => 'W',
        .y => 'Y',
        .z => 'Z',
        .num_1, .num_2, .num_3, .num_4, .num_5, .num_6, .num_7, .num_8, .num_9 => @intCast('1' + @backingInt(code) - @backingInt(types.KeyCode.num_1)),
        else => 0,
    };
}

// All user-configurable settings shared across platforms (1:1 with original sniplite).
pub const Config = struct {
    // General
    language: Language = .system,
    theme: Theme = .auto,
    system_dark: bool = false,
    system_language: Language = .en,
    show_tray_icon: bool = true,
    autostart: bool = false,
    auto_update: bool = false,
    open_capture_on_launch: bool = false,

    // Capture
    also_save_on_copy: bool = false,
    save_quiet: bool = false, // Save button writes to save_dir without a dialog.
    auto_copy_on_double_click: bool = true,
    file_name_rule: i32 = 0,
    app_name_prefix: bool = false,
    app_title_mode: i32 = 0,
    exit_ask: ExitAskMode = .esc_only,
    detect_mode: DetectMode = .controls,
    remember_tools: bool = true,
    last_tool: u8 = 0, // ToolKind picked in the last capture.
    last_size: u8 = 1, // Thickness preset picked in the last capture.
    last_custom_size: i32 = 0, // Custom thickness (px) from the slider.
    shape_tool: u8 = 1,
    brush_tool: u8 = 5,
    stroke_choice: u8 = 0,
    text_style: u8 = annotation.TEXT_SHADOW,
    text_outline_color: u32 = 0,
    capture_gdi: bool = false,
    hdr_output: bool = false,
    uniform_arrow: bool = false,
    default_format: types.ImageFormat = .png,

    // Pin
    pin_always_on_top: bool = true,
    pin_text_enabled: bool = true,
    pin_borderless: bool = false,

    // Record
    rec_follow_save_dir: bool = true,
    rec_format: RecFormat = .mp4,
    rec_fps_index: usize = 4,
    rec_quality: RecQuality = .auto,
    rec_kbps: i32 = 8000,
    rec_countdown: i32 = 3,
    rec_border: bool = true,
    rec_cursor: bool = true,
    rec_click_fx: bool = false,
    rec_toolbar: bool = true,
    rec_audio: i32 = 0,

    // Color Picker
    picker_hex_default: bool = true,
    picker_live: bool = false,

    // OCR
    ocr_enabled: bool = true,
    ocr_preserve_table: bool = true,

    // Hotkeys & Exclusions
    yield_hotkey_fullscreen: bool = false,
    block_apps: [1024]u8 = @splat(0),

    // Fixed-capacity UTF-8 buffers for paths and custom hotkeys
    pictures: [1024]u8 = @splat(0),
    last_dir: [1024]u8 = @splat(0),
    save_dir: [1024]u8 = @splat(0),
    save_dir_len: usize = 0,
    rec_dir: [1024]u8 = @splat(0),
    rec_dir_len: usize = 0,
    hotkeys: [HOTKEY_COUNT][32]u8 = init_default_hotkeys(),
    hotkey_lens: [HOTKEY_COUNT]usize = init_default_hotkey_lens(),
    editor_keys: [EDITOR_COUNT]Hotkey = DEFAULT_EDITOR_KEYS,
    palette: [types.PALETTE_SIZE]u32 = annotation.DEFAULT_PALETTE,

    pub fn editor_binding(self: *const Config, event: *const types.KeyEvent) EditorAction {
        const synthetic = event.virtual_key == 0;
        const key = if (synthetic) synthetic_key(event.key) else event.virtual_key;
        if (key == 0) return .none;
        const mods = if (synthetic and event.modifiers & types.MOD_SUPER != 0)
            (event.modifiers & ~types.MOD_SUPER) | types.MOD_CTRL
        else
            event.modifiers;
        const hk = editor_key(key, mods) orelse return .none;
        const keys = if (synthetic) &DEFAULT_EDITOR_KEYS else &self.editor_keys;
        for (keys, 0..) |binding, i| {
            if (std.meta.eql(binding, hk)) return @fromBackingInt(@intCast(i + 1));
        }
        if (std.meta.eql(hk, ctrl_shift('Z')) and std.meta.eql(keys[@backingInt(EditorAction.redo) - 1], ctrl('Y'))) return .redo;
        return .none;
    }

    pub fn editor_label(self: *const Config, action: EditorAction, buf: *[32]u8) []const u8 {
        if (action == .none) return "";
        var hk = self.editor_keys[@backingInt(action) - 1];
        if (hk.key == 0) return "";
        if (@import("builtin").os.tag == .macos and hk.modifiers & types.MOD_CTRL != 0)
            hk.modifiers = (hk.modifiers & ~types.MOD_CTRL) | types.MOD_SUPER;
        return hk.label(buf) orelse "";
    }

    pub fn is_dark(self: *const Config) bool {
        return self.theme == .dark or (self.theme == .auto and self.system_dark);
    }

    pub fn active_language(self: *const Config) Language {
        return if (self.language == .system) self.system_language else self.language;
    }

    fn init_default_hotkeys() [HOTKEY_COUNT][32]u8 {
        var out: [HOTKEY_COUNT][32]u8 = @splat(@splat(0));
        for (0..HOTKEY_COUNT) |i| {
            const s = DEFAULT_HOTKEYS[i];
            @memcpy(out[i][0..s.len], s);
        }
        return out;
    }

    fn init_default_hotkey_lens() [HOTKEY_COUNT]usize {
        var out: [HOTKEY_COUNT]usize = @splat(0);
        for (0..HOTKEY_COUNT) |i| {
            out[i] = DEFAULT_HOTKEYS[i].len;
        }
        return out;
    }

    // A process override must never leak into the INI. The preferences
    // view and the editor see the same shortcut as the host registration.
    pub fn effective_key(self: *const Config, overrides: ?*const TemporaryKeys, idx: usize) []const u8 {
        if (overrides) |keys| {
            if (idx < keys.len and keys[idx][0] != 0) return std.mem.sliceTo(&keys[idx], 0);
        }
        return self.hotkey_slice(idx);
    }

    // Return the saved shortcut even if a temporary binding is active.
    pub fn hotkey_slice(self: *const Config, idx: usize) []const u8 {
        if (idx >= HOTKEY_COUNT) return "None";
        const n = @min(self.hotkey_lens[idx], self.hotkeys[idx].len);
        return if (n > 0) self.hotkeys[idx][0..n] else "None";
    }

    // Set a hotkey string into slot idx.
    pub fn set_hotkey(self: *Config, idx: usize, text: []const u8) void {
        if (idx >= HOTKEY_COUNT) return;
        const n = @min(text.len, self.hotkeys[idx].len - 1);
        @memset(&self.hotkeys[idx], 0);
        @memcpy(self.hotkeys[idx][0..n], text[0..n]);
        self.hotkey_lens[idx] = n;
    }

    // Restore settings for one page index back to original sniplite defaults.
    pub fn restore_page_defaults(self: *Config, page_index: u32) void {
        const def = Config{};
        switch (page_index) {
            0 => {
                self.language = def.language;
                self.theme = def.theme;
                self.show_tray_icon = def.show_tray_icon;
                self.autostart = def.autostart;
                self.open_capture_on_launch = def.open_capture_on_launch;
            },
            1 => {
                _ = self.set_dir(false, "");
                self.also_save_on_copy = def.also_save_on_copy;
                self.save_quiet = def.save_quiet;
                self.auto_copy_on_double_click = def.auto_copy_on_double_click;
                self.file_name_rule = def.file_name_rule;
                self.app_name_prefix = def.app_name_prefix;
                self.app_title_mode = def.app_title_mode;
                self.exit_ask = def.exit_ask;
                self.detect_mode = def.detect_mode;
                self.remember_tools = def.remember_tools;
                self.last_tool = def.last_tool;
                self.last_size = def.last_size;
                self.last_custom_size = def.last_custom_size;
                self.shape_tool = def.shape_tool;
                self.brush_tool = def.brush_tool;
                self.stroke_choice = def.stroke_choice;
                self.text_style = def.text_style;
                self.text_outline_color = def.text_outline_color;
                self.palette = def.palette;
                self.capture_gdi = def.capture_gdi;
                self.hdr_output = def.hdr_output;
                self.default_format = def.default_format;
                self.uniform_arrow = def.uniform_arrow;
            },
            2 => {
                self.pin_always_on_top = def.pin_always_on_top;
                self.pin_text_enabled = def.pin_text_enabled;
                self.pin_borderless = def.pin_borderless;
            },
            3 => {
                self.rec_follow_save_dir = def.rec_follow_save_dir;
                _ = self.set_dir(true, "");
                self.rec_format = def.rec_format;
                self.rec_fps_index = def.rec_fps_index;
                self.rec_quality = def.rec_quality;
                self.rec_kbps = def.rec_kbps;
                self.rec_countdown = def.rec_countdown;
                self.rec_border = def.rec_border;
                self.rec_cursor = def.rec_cursor;
                self.rec_click_fx = def.rec_click_fx;
                self.rec_toolbar = def.rec_toolbar;
                self.rec_audio = def.rec_audio;
            },
            4 => {
                self.picker_hex_default = def.picker_hex_default;
                self.picker_live = def.picker_live;
            },
            5 => {
                self.ocr_enabled = def.ocr_enabled;
                self.ocr_preserve_table = def.ocr_preserve_table;
            },
            6 => {
                self.yield_hotkey_fullscreen = def.yield_hotkey_fullscreen;
                self.block_apps[0] = 0;
                self.hotkeys = def.hotkeys;
                self.hotkey_lens = def.hotkey_lens;
                self.editor_keys = def.editor_keys;
            },
            8 => self.auto_update = def.auto_update,
            else => {},
        }
    }

    // Reject overlong UTF-8 paths instead of storing a partial folder name.
    pub fn set_text(buf: *[1024]u8, path: []const u8) bool {
        if (path.len >= buf.len or !std.unicode.utf8ValidateSlice(path) or std.mem.indexOfAny(u8, path, "\x00\r\n") != null) return false;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return true;
    }

    pub fn set_dir(self: *Config, recording: bool, path: []const u8) bool {
        if (!set_text(if (recording) &self.rec_dir else &self.save_dir, path)) return false;
        if (recording) self.rec_dir_len = path.len else self.save_dir_len = path.len;
        return true;
    }

    pub fn output_dir(self: *const Config, recording: bool) [:0]const u8 {
        if (recording and !self.rec_follow_save_dir and self.rec_dir_len != 0) return self.rec_dir[0..self.rec_dir_len :0];
        if (self.save_dir_len != 0) return self.save_dir[0..self.save_dir_len :0];
        return self.pictures[0..std.mem.sliceTo(&self.pictures, 0).len :0];
    }

    // Match the seven timestamp formats shown in the capture settings.
    pub fn file_stem(self: *const Config, date: *const [6]u16, buf: []u8) ![]const u8 {
        const rule = self.file_name_rule;
        const prefix = if (rule < 2) "sniplite_" else if (rule < 4) "Screenshot_" else "";
        const dash = if (rule & 1 == 0 and rule < 6) "-" else "";
        var out = std.Io.Writer.fixed(buf);
        try out.print("{s}{d:0>4}", .{ prefix, date[0] });
        for (date[1..], 1..) |part, i| {
            const sep = if (i == 3) (if (rule == 6) "" else "_") else dash;
            try out.print("{s}{d:0>2}", .{ sep, part });
        }
        return out.buffered();
    }

    // Only these settings can change in the overlay. Keep paths and hotkeys
    // out of the snapshot taken after each successful preference change.
    pub const Tools = struct {
        palette: [types.PALETTE_SIZE]u32,
        picker_hex_default: bool,
        uniform_arrow: bool,
        shape_tool: u8,
        brush_tool: u8,
        stroke_choice: u8,
        last_tool: u8,
        last_size: u8,
        last_custom_size: i32,
        text_style: u8,
        text_outline_color: u32,
    };

    pub fn tools(self: *const Config) Tools {
        var result: Tools = undefined;
        inline for (comptime std.meta.fieldNames(Tools)) |name| {
            @field(result, name) = @field(self, name);
        }
        result.uniform_arrow = self.arrow_uniform();
        return result;
    }

    pub fn arrow_uniform(self: *const Config) bool {
        return if (self.stroke_choice >= 3) self.stroke_choice >= 6 else self.uniform_arrow;
    }

    // Only cache the last-used variants when the user opts in.
    pub fn tool_settings_changed(self: *const Config, saved: *const Tools) bool {
        return self.picker_hex_default != saved.picker_hex_default or self.arrow_uniform() != saved.uniform_arrow or
            self.text_outline_color != saved.text_outline_color or !std.mem.eql(u32, &self.palette, &saved.palette) or
            (self.remember_tools and (self.shape_tool != saved.shape_tool or
                self.brush_tool != saved.brush_tool or self.stroke_choice != saved.stroke_choice or
                self.last_tool != saved.last_tool or self.last_size != saved.last_size or
                self.last_custom_size != saved.last_custom_size or self.text_style != saved.text_style));
    }

    pub fn parse_ini(self: *Config, text: []const u8) void {
        ini_file.parse(self, text);
    }

    // Write changed settings, retaining section contents and other sections.
    pub fn merge_ini(self: *const Config, original: []const u8, out_buf: []u8) ![]const u8 {
        return ini_file.merge(self, null, original, out_buf);
    }

    // Rebase our edits on the latest file, including changes made externally.
    pub fn merge_changes(self: *const Config, baseline: *const Config, original: []const u8, out_buf: []u8) ![]const u8 {
        return ini_file.merge(self, baseline, original, out_buf);
    }

    pub fn format_ini(self: *const Config, out_buf: []u8) ![]const u8 {
        return self.merge_ini("", out_buf);
    }

    // GIF stores hundredths of a second, so use the nearest supported rate.
    pub fn frame_rate_index(self: *const Config) usize {
        return if (self.rec_format == .gif) @min(self.rec_fps_index, RECORD_FPS.len - 2) else self.rec_fps_index;
    }
};

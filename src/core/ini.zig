//
// ini.zig
//
// Read and edit the [sniplite] section without reformatting the rest of the file.
//

const std = @import("std");
const config = @import("config.zig");
const annotation = @import("annotation.zig");
const Config = config.Config;
const Text = []const u8;
const eq = std.ascii.eqlIgnoreCase;
const bom = "\xef\xbb\xbf";

const languages = [_]Text{ "auto", "en", "zh-CN", "zh-TW", "ja", "ko", "fr", "de", "es" };
const themes = [_]Text{ "auto", "light", "dark" };
const detects = [_]Text{ "controls", "windows", "elements" };
const formats = [_]Text{ "mp4", "gif", "wmv" };
const quality = [_]Text{ "auto", "small", "high", "custom" };
const audio = [_]Text{ "off", "system", "mic", "both" };
const patterns = [_]Text{ "solid", "dashed", "dotted" };
const shapes = [_]Text{ "rectangle", "ellipse", "star" };
const shape_ids = [_]u8{ 1, 2, 12 };
const filenames = [_]Text{
    "sniplite_yyyy-MM-dd_HH-mm-ss",   "sniplite_yyyyMMdd_HHmmss",
    "Screenshot_yyyy-MM-dd_HH-mm-ss", "Screenshot_yyyyMMdd_HHmmss",
    "yyyy-MM-dd_HH-mm-ss",            "yyyyMMdd_HHmmss",
    "yyyyMMddHHmmss",
};
const hotkeys = [config.HOTKEY_COUNT]Text{
    "hotkey",        "copy_hotkey",   "quick_hotkey", "pin_hotkey",      "toggle_hotkey",
    "pick_hotkey",   "record_hotkey", "ocr_hotkey",   "ocr_copy_hotkey", "long_hotkey",
    "window_hotkey",
};

const Key = enum(u8) {
    lang,
    theme,
    tray,
    autostart,
    auto_update,
    open_capture,
    save_dir,
    also_save,
    save_quiet,
    double_click_copy,
    file_name,
    app_name,
    app_title,
    exit_ask,
    exit_ask_right,
    detect,
    remember_tools,
    capture,
    hdr_output,
    image_format,
    pin_top,
    pin_text,
    pin_borderless,
    rec_dir,
    rec_previous,
    last_dir,
    block_apps,
    rec_format,
    rec_fps,
    rec_quality,
    rec_kbps,
    rec_countdown,
    rec_border,
    rec_cursor,
    rec_audio,
    rec_click_fx,
    rec_toolbar,
    color_hex,
    picker_live,
    ocr_enabled,
    ocr_preserve_table,
    block_fullscreen,
    tool_shape,
    tool_brush,
    tool_stroke,
    tool_line_pattern,
    tool_arrow_head,
    tool_arrow_pattern,
    tool_text_bold,
    tool_text_italic,
    tool_text_shadow,
    tool_text_outline,
    tool_text_outline_color,
    last_tool,
    last_size,
    last_custom_size,
};
const flags = [_]struct { Key, Text }{
    .{ .tray, "show_tray_icon" },                   .{ .autostart, "autostart" },                      .{ .auto_update, "auto_update" },
    .{ .open_capture, "open_capture_on_launch" },   .{ .also_save, "also_save_on_copy" },              .{ .save_quiet, "save_quiet" },        .{ .double_click_copy, "auto_copy_on_double_click" },
    .{ .app_name, "app_name_prefix" },              .{ .remember_tools, "remember_tools" },
    .{ .hdr_output, "hdr_output" },                 .{ .pin_top, "pin_always_on_top" },                .{ .pin_text, "pin_text_enabled" },
    .{ .pin_borderless, "pin_borderless" },
    .{ .rec_border, "rec_border" },                 .{ .rec_cursor, "rec_cursor" },                    .{ .rec_click_fx, "rec_click_fx" },
    .{ .rec_toolbar, "rec_toolbar" },
    .{ .color_hex, "picker_hex_default" },          .{ .picker_live, "picker_live" },                  .{ .ocr_enabled, "ocr_enabled" },
    .{ .ocr_preserve_table, "ocr_preserve_table" }, .{ .block_fullscreen, "yield_hotkey_fullscreen" },
};
const hk = std.meta.fieldNames(Key).len;
const bind = hk + hotkeys.len;
const swatch = bind + config.EDITOR_COUNT;
const count = swatch + @import("types.zig").PALETTE_SIZE;
// Pack the key names once. Small offsets replace two machine words and a
// relocation per key, including every editor binding and colour swatch.
const names = blk: {
    @setEvalBranchQuota(10000);
    var keys: [count]Text = undefined;
    for (std.meta.fieldNames(Key), 0..) |key, i| keys[i] = key;
    for (hotkeys, hk..) |key, i| keys[i] = key;
    for (config.EDITOR_NAMES, bind..) |key, i| keys[i] = "bind_" ++ key;
    for (swatch..count) |i| keys[i] = std.fmt.comptimePrint("swatch_{d}", .{i - swatch + 1});
    var offsets: [count + 1]u16 = undefined;
    var bytes: Text = "";
    for (keys, 0..) |key, i| {
        offsets[i] = bytes.len;
        bytes = bytes ++ key;
    }
    offsets[count] = bytes.len;
    break :blk .{ .bytes = bytes, .offsets = offsets };
};

fn name_at(id: usize) Text {
    return names.bytes[names.offsets[id]..names.offsets[id + 1]];
}

fn key_id(key: Text) ?u8 {
    for (0..count) |id| if (eq(name_at(id), key)) return @intCast(id);
    return null;
}

fn index(words: []const Text, value: Text) ?u8 {
    for (words, 0..) |word, i| if (eq(value, word)) return @intCast(i);
    return null;
}

fn decimal(value: Text) ?u32 {
    if (value.len == 0) return null;
    var n: u32 = 0;
    for (value) |c| {
        if (!std.ascii.isDigit(c) or n > 200000) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

// Windows profile integers allow signs, a hexadecimal prefix and trailing comments.
fn boolean(value: Text, preview: bool) bool {
    if (preview and (eq(value, "true") or eq(value, "yes"))) return true;
    var p: usize = @intFromBool(value.len != 0 and (value[0] == '-' or value[0] == '+'));
    const hex = value.len >= p + 2 and eq(value[p..][0..2], "0x");
    if (hex) p += 2;
    const base: u8 = if (hex) 16 else 10;
    var n: u32 = 0;
    for (value[p..]) |c| {
        const d = std.fmt.charToDigit(c, base) catch break;
        n = n *% base +% d;
    }
    return n != 0;
}

// The early 2.0 preview used numeric options and a few different key names.
// Only the reader knows those names. All saves use the original vocabulary.
fn preview_key(key: Text) ?u8 {
    const aliases = [_]struct { Text, Key }{
        .{ "language", .lang },                .{ "name_rule", .file_name },                      .{ "low_memory", .capture },
        .{ "capture_gdi", .capture },          .{ "pin_always_on_top", .pin_top },                .{ "pin_text_enabled", .pin_text },
        .{ "picker_hex_default", .color_hex }, .{ "yield_hotkey_fullscreen", .block_fullscreen }, .{ "shape_tool", .tool_shape },
        .{ "brush_tool", .tool_brush },        .{ "stroke_choice", .tool_stroke },                .{ "uniform_arrow", .tool_arrow_head },
        .{ "rec_follow_save", .rec_previous },
    };
    for (aliases) |pair| if (eq(key, pair[0])) return @backingInt(pair[1]);
    if (std.mem.startsWith(u8, key, "hotkey_")) {
        const n = decimal(key[7..]) orelse return null;
        if (n < hotkeys.len) return @intCast(hk + n);
    }
    if (std.mem.startsWith(u8, key, "color_")) {
        const n = decimal(key[6..]) orelse return null;
        if (n < count - swatch) return @intCast(swatch + n);
    }
    return key_id(key);
}

fn choice(value: Text, words: []const Text, preview: bool) ?u8 {
    if (!preview) return index(words, value);
    const n = decimal(value) orelse return null;
    return if (n < words.len) @intCast(n) else null;
}

fn style_bit(key: Key) u8 {
    return switch (key) {
        .tool_text_bold => annotation.TEXT_BOLD,
        .tool_text_italic => annotation.TEXT_ITALIC,
        .tool_text_outline => annotation.TEXT_OUTLINE,
        else => annotation.TEXT_SHADOW,
    };
}

fn apply(cfg: *Config, id: u8, value: Text, preview: bool) void {
    if (id >= swatch or id == @backingInt(Key.tool_text_outline_color)) {
        const rgb = if (value.len == 7 and value[0] == '#') value[1..] else value;
        if ((!preview and rgb.len != 6) or rgb.len > 6) return;
        for (rgb) |c| if (!std.ascii.isHex(c)) return;
        const dest = if (id >= swatch) &cfg.palette[id - swatch] else &cfg.text_outline_color;
        dest.* = std.fmt.parseInt(u24, rgb, 16) catch return;
        return;
    }
    if (id >= hk) {
        const parsed = config.Hotkey.parse(value) orelse return;
        if (id >= bind) {
            cfg.editor_keys[id - bind] = config.editor_key(parsed.key, parsed.modifiers) orelse return;
        } else {
            var buf: [32]u8 = undefined;
            cfg.set_hotkey(id - hk, parsed.label(&buf) orelse return);
        }
        return;
    }
    const key: Key = @fromBackingInt(id);
    if (key == .last_dir or key == .block_apps) {
        _ = Config.set_text(if (key == .last_dir) &cfg.last_dir else &cfg.block_apps, value);
        return;
    }
    if (key == .save_dir or key == .rec_dir) {
        if (cfg.set_dir(key == .rec_dir, value) and key == .rec_dir and !preview)
            cfg.rec_follow_save_dir = value.len == 0;
        return;
    }
    if (key == .rec_previous) {
        if (preview) cfg.rec_follow_save_dir = boolean(value, true) else if (cfg.rec_follow_save_dir) {
            _ = cfg.set_dir(true, value);
        }
        return;
    }
    if (value.len == 0 or value.len >= 64) return;
    inline for (flags) |flag| if (key == flag[0]) {
        @field(cfg, flag[1]) = boolean(value, preview);
        return;
    };
    const win = @import("builtin").os.tag == .windows;
    switch (key) {
        .lang => cfg.language = @fromBackingInt(choice(value, &languages, preview) orelse 0),
        .theme => cfg.theme = @fromBackingInt(choice(value, &themes, preview) orelse return),
        .file_name => cfg.file_name_rule = choice(value, &filenames, preview) orelse return,
        .app_title => cfg.app_title_mode = @intFromBool(boolean(value, preview)),
        .exit_ask, .exit_ask_right => {
            if (preview) {
                const n = decimal(value) orelse return;
                if (n <= 3) cfg.exit_ask = @fromBackingInt(@as(i32, @intCast(n)));
            } else {
                const mask: i32 = if (key == .exit_ask) 1 else 2;
                cfg.exit_ask = @fromBackingInt((@backingInt(cfg.exit_ask) & ~mask) | if (boolean(value, false)) mask else 0);
            }
        },
        .detect => cfg.detect_mode = @fromBackingInt(choice(value, &detects, preview) orelse return),
        .capture => cfg.capture_gdi = if (preview) boolean(value, true) else eq(value, "gdi"),
        .image_format => cfg.default_format = if (eq(value, "jpg") or eq(value, "jpeg") or eq(value, "1")) .jpeg else .png,
        .rec_format => {
            const format = choice(value, &formats, preview) orelse return;
            if (win or format != 2) cfg.rec_format = @fromBackingInt(format);
        },
        .rec_audio => cfg.rec_audio = choice(value, &audio, preview) orelse return,
        .rec_quality => cfg.rec_quality = @fromBackingInt(choice(value, &quality, preview) orelse return),
        .rec_fps => {
            const n = decimal(value) orelse return;
            if (n > 60) return;
            cfg.rec_fps_index = if (preview)
                std.mem.indexOfScalar(u8, &config.FPS_IDS, @intCast(n)) orelse return
            else
                std.mem.indexOfScalar(i32, &config.RECORD_FPS, @intCast(n)) orelse return;
        },
        .rec_countdown => {
            const n = decimal(value) orelse return;
            if (n <= 9) cfg.rec_countdown = @intCast(n);
        },
        .rec_kbps => {
            const n = decimal(value) orelse return;
            if (n >= 100 and n <= 200000) cfg.rec_kbps = @intCast(n);
        },
        .tool_shape => {
            if (preview) {
                const n = decimal(value) orelse return;
                for (shape_ids) |shape| if (n == shape) {
                    cfg.shape_tool = shape;
                    break;
                };
            } else cfg.shape_tool = shape_ids[index(&shapes, value) orelse return];
        },
        .tool_brush => {
            if (preview) {
                const n = decimal(value) orelse return;
                if (n == 5 or n == 6) cfg.brush_tool = @intCast(n);
            } else cfg.brush_tool = if (eq(value, "marker")) 6 else 5;
        },
        .tool_stroke => {
            if (preview) {
                const n = decimal(value) orelse return;
                if (n <= 8) cfg.stroke_choice = @intCast(n);
            } else cfg.stroke_choice = if (eq(value, "arrow")) 3 else 0;
        },
        .tool_line_pattern => if (cfg.stroke_choice < 3) {
            cfg.stroke_choice = index(&patterns, value) orelse return;
        },
        .tool_arrow_head => {
            cfg.uniform_arrow = if (preview) boolean(value, true) else eq(value, "uniform");
            if (!preview and cfg.stroke_choice >= 3 and cfg.uniform_arrow) cfg.stroke_choice = 6;
        },
        .tool_arrow_pattern => if (cfg.stroke_choice >= 3) {
            cfg.stroke_choice += index(&patterns, value) orelse return;
        },
        .tool_text_bold, .tool_text_italic, .tool_text_shadow, .tool_text_outline => {
            const bit = style_bit(key);
            if (eq(value, "on")) cfg.text_style |= bit else if (eq(value, "off")) cfg.text_style &= ~bit;
        },
        .last_tool => {
            const n = decimal(value) orelse return;
            if (n <= @backingInt(annotation.ToolKind.star)) cfg.last_tool = @intCast(n);
        },
        .last_size => {
            const n = decimal(value) orelse return;
            if (n <= 12) cfg.last_size = @intCast(n);
        },
        .last_custom_size => {
            const n = decimal(value) orelse return;
            if (n <= 200) cfg.last_custom_size = @intCast(n);
        },
        else => unreachable,
    }
}

fn digit(b: bool) Text {
    return if (b) "1" else "0";
}

fn render(cfg: *const Config, id: usize, buf: *[32]u8) ?Text {
    if (id >= swatch or id == @backingInt(Key.tool_text_outline_color)) {
        const color = if (id >= swatch) cfg.palette[id - swatch] else cfg.text_outline_color;
        buf[0..6].* = @import("pixel.zig").hex_rgb(color);
        return buf[0..6];
    }
    if (id >= bind) return cfg.editor_keys[id - bind].label(buf);
    if (id >= hk) {
        const value = cfg.hotkey_slice(id - hk);
        if (std.mem.indexOf(u8, value, "Cmd+")) |pos| {
            @memcpy(buf[0..value.len], value);
            @memcpy(buf[pos..][0..3], "Win");
            return buf[0..value.len];
        }
        return value;
    }
    const key: Key = @fromBackingInt(@as(u8, @intCast(id)));
    inline for (flags) |flag| if (key == flag[0]) return digit(@field(cfg, flag[1]));
    return switch (key) {
        .lang => languages[@intCast(@backingInt(cfg.language))],
        .theme => themes[@intCast(@backingInt(cfg.theme))],
        .save_dir => cfg.save_dir[0..cfg.save_dir_len],
        .last_dir => std.mem.sliceTo(&cfg.last_dir, 0),
        .block_apps => std.mem.sliceTo(&cfg.block_apps, 0),
        .rec_dir => if (cfg.rec_follow_save_dir) "" else cfg.rec_dir[0..cfg.rec_dir_len],
        .rec_previous => if (cfg.rec_follow_save_dir) cfg.rec_dir[0..cfg.rec_dir_len] else null,
        .file_name => filenames[@intCast(cfg.file_name_rule)],
        .app_title => digit(cfg.app_title_mode != 0),
        .exit_ask => digit(@backingInt(cfg.exit_ask) & 1 != 0),
        .exit_ask_right => digit(@backingInt(cfg.exit_ask) & 2 != 0),
        .detect => detects[@intCast(@backingInt(cfg.detect_mode))],
        .capture => if (cfg.capture_gdi) "gdi" else "dxgi",
        .image_format => if (cfg.default_format == .jpeg) "jpg" else "png",
        .rec_format => formats[@intCast(@backingInt(cfg.rec_format))],
        .rec_audio => audio[@intCast(cfg.rec_audio)],
        .rec_quality => quality[@intCast(@backingInt(cfg.rec_quality))],
        .rec_fps, .rec_countdown, .rec_kbps => std.fmt.bufPrint(buf, "{d}", .{switch (key) {
            .rec_fps => config.RECORD_FPS[cfg.rec_fps_index],
            .rec_countdown => cfg.rec_countdown,
            else => cfg.rec_kbps,
        }}) catch unreachable,
        .tool_shape => shapes[std.mem.indexOfScalar(u8, &shape_ids, cfg.shape_tool) orelse 0],
        .tool_brush => if (cfg.brush_tool == 6) "marker" else "pen",
        .tool_stroke => if (cfg.stroke_choice >= 3) "arrow" else "line",
        .tool_line_pattern => if (cfg.stroke_choice < 3) patterns[cfg.stroke_choice] else null,
        .tool_arrow_pattern => if (cfg.stroke_choice >= 3) patterns[cfg.stroke_choice % 3] else null,
        .tool_arrow_head => if (cfg.arrow_uniform()) "uniform" else "tapered",
        .tool_text_bold, .tool_text_italic, .tool_text_shadow, .tool_text_outline => if (cfg.text_style & style_bit(key) != 0) "on" else "off",
        .last_tool => std.fmt.bufPrint(buf, "{d}", .{cfg.last_tool}) catch unreachable,
        .last_size => std.fmt.bufPrint(buf, "{d}", .{cfg.last_size}) catch unreachable,
        .last_custom_size => std.fmt.bufPrint(buf, "{d}", .{cfg.last_custom_size}) catch unreachable,
        else => unreachable,
    };
}

const Lines = struct {
    text: Text,
    pos: usize = 0,

    fn next(self: *Lines) ?Text {
        const start = self.pos;
        if (start == self.text.len) return null;
        const n = start + (std.mem.indexOfAny(u8, self.text[start..], "\r\n") orelse (self.text.len - start));
        self.pos = n;
        if (n < self.text.len and self.text[n] == '\r') self.pos += 1;
        if (self.pos < self.text.len and self.text[self.pos] == '\n') self.pos += 1;
        return std.mem.trim(u8, self.text[start..n], " \t");
    }
};

const Section = struct {
    header: usize = 0,
    preamble: usize = 0,
    start: usize = 0,
    end: usize,
    kind: enum { empty, unknown, preview, sniplite } = .empty,

    fn find(text: Text) Section {
        var s = Section{ .end = text.len };
        var lines = Lines{ .text = text };
        var inside = false;
        var first = text.len;
        while (true) {
            const start = lines.pos;
            const line = lines.next() orelse break;
            if (line.len == 0 or line[0] == ';' or line[0] == '#') continue;
            if (s.kind == .empty) {
                first = start;
                s.kind = .unknown;
            }
            if (line[0] != '[') continue;
            const close = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            if (inside) {
                s.end = start;
                if (s.kind == .sniplite) break;
                inside = false;
            }
            const name = std.mem.trim(u8, line[1..close], " \t");
            const native = eq(name, "sniplite");
            if (native or (s.kind != .preview and eq(name, "sniplite-next"))) {
                s = .{ .header = start, .start = lines.pos, .end = text.len, .kind = if (native) .sniplite else .preview };
                inside = true;
            } else if (s.kind == .unknown) s.end = @min(s.end, start);
        }
        // Drop only the opening comment block of a sniplite file. Keep
        // comments inside sections and any unrelated section before ours.
        if (s.kind == .empty or s.header == first) s.preamble = first;
        return s;
    }
};

const Entry = struct {
    key: Text,
    value: Text,

    fn read(line: Text) ?Entry {
        if (line.len == 0 or line[0] == '#' or line[0] == ';') return null;
        const pos = std.mem.indexOfScalar(u8, line, '=') orelse return null;
        const key = std.mem.trimEnd(u8, line[0..pos], " \t");
        var value = std.mem.trimStart(u8, line[pos + 1 ..], " \t");
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[0] == value[value.len - 1])
            value = value[1 .. value.len - 1];
        return .{ .key = key, .value = value };
    }
};

// Store slices, never a second copy of the INI. Ordered slots keep edits in
// source order. Applying in key order makes dependent settings independent
// of whether the corresponding line appeared first or last in the file.
const Entries = struct {
    values: [count]?Text = @splat(null),
    order: [count]u8 = undefined,
    len: usize = 0,

    fn load(self: *Entries, cfg: *Config, section: Text, preview: bool) void {
        var quick: ?Text = null;
        var lines = Lines{ .text = section };
        while (lines.next()) |line| {
            const entry = Entry.read(line) orelse continue;
            if (quick == null and eq(entry.key, "quick_dir")) quick = entry.value;
            const id = (if (preview) preview_key(entry.key) else key_id(entry.key)) orelse continue;
            if (self.values[id] != null) continue;
            self.values[id] = entry.value;
            self.order[self.len] = id;
            self.len += 1;
        }
        if (!preview) cfg.auto_update = true;
        if (self.values[@backingInt(Key.save_dir)] == null) {
            if (quick) |path| _ = cfg.set_dir(false, path);
        }
        for (self.values, 0..) |value, i| {
            if (value) |v| apply(cfg, @intCast(i), v, preview);
        }
    }
};

fn without_bom(text: Text) Text {
    return if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text;
}

fn checked(text: Text) !Section {
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text))
        return error.InvalidIni;
    const s = Section.find(text);
    if (s.kind == .unknown) return error.InvalidIni;
    return s;
}

pub fn valid(text: Text) bool {
    _ = checked(without_bom(text)) catch return false;
    return true;
}

pub fn parse(cfg: *Config, original: Text) void {
    const body = without_bom(original);
    const section = Section.find(body);
    var entries = Entries{};
    entries.load(cfg, body[section.start..section.end], section.kind != .sniplite);
}

const Output = struct {
    buf: []u8,
    len: usize = 0,

    fn add(self: *Output, value: Text) !void {
        if (value.len > self.buf.len - self.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.len..][0..value.len], value);
        self.len += value.len;
    }

    fn newline(self: *Output, eol: Text) !void {
        if (self.len != 0 and self.buf[self.len - 1] != '\n' and self.buf[self.len - 1] != '\r') try self.add(eol);
    }

    fn setting(self: *Output, value: Text, quoted: bool) !void {
        if (std.mem.indexOfAny(u8, value, "\x00\r\n") != null) return error.InvalidIni;
        const quote = !quoted and (std.mem.trim(u8, value, " \t").len != value.len or
            (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]));
        if (quote) try self.add("\"");
        try self.add(value);
        if (quote) try self.add("\"");
    }
};

fn changed(cfg: *const Config, old: *const Config, id: usize, buf: *[32]u8) ?Text {
    const value = render(cfg, id, buf) orelse return null;
    var scratch: [32]u8 = undefined;
    const before = render(old, id, &scratch) orelse return value;
    return if (std.mem.eql(u8, value, before)) null else value;
}

pub fn merge(cfg: *const Config, baseline: ?*const Config, original: Text, buf: []u8) !Text {
    const text = without_bom(original);
    const prefix = original.len - text.len;
    const s = try checked(text);
    const eol = if (std.mem.indexOfAny(u8, text, "\r\n")) |p|
        text[p..][0..if (std.mem.startsWith(u8, text[p..], "\r\n")) @as(usize, 2) else 1]
    else if (@import("builtin").os.tag == .windows) "\r\n" else "\n";
    var out = Output{ .buf = buf };
    try out.add(original[0..prefix]);
    var tmp: [32]u8 = undefined;
    var entries = Entries{};
    var disk: Config = undefined;
    const old = baseline orelse &disk;
    if (s.kind == .sniplite or (s.kind == .preview and baseline != null)) {
        inline for (comptime std.meta.fieldNames(Config)) |name| @field(disk, name) = @field(Config{}, name);
        entries.load(&disk, text[s.start..s.end], s.kind == .preview);
    }
    if (s.kind == .sniplite) {
        var start = s.preamble;
        for (entries.order[0..entries.len]) |id| {
            const value = changed(cfg, old, id, &tmp) orelse continue;
            const raw = entries.values[id].?;
            const pos = @intFromPtr(raw.ptr) - @intFromPtr(text.ptr);
            try out.add(text[start..pos]);
            try out.setting(value, text[pos - 1] == '"' or text[pos - 1] == '\'');
            start = pos + raw.len;
        }
        try out.add(text[start..s.end]);
    } else {
        // Import the numeric preview once. Only its known keys are replaced.
        try out.add(text[s.preamble..if (s.kind == .preview) s.header else s.end]);
        if (out.len > prefix) try out.newline(eol);
        try out.add("[sniplite]");
        try out.add(eol);
        if (s.kind == .preview) {
            var lines = Lines{ .text = text[s.start..s.end] };
            while (true) {
                const start = lines.pos;
                const line = lines.next() orelse break;
                if (Entry.read(line)) |entry| {
                    if (preview_key(entry.key) != null) continue;
                }
                try out.add(lines.text[start..lines.pos]);
            }
        }
    }
    for (0..count) |id| {
        if (s.kind == .sniplite and entries.values[id] != null) continue;
        const source = if (s.kind == .preview and baseline != null and changed(cfg, old, id, &tmp) == null) &disk else cfg;
        if (s.kind != .sniplite and id >= bind and id < swatch and
            std.meta.eql(source.editor_keys[id - bind], config.DEFAULT_EDITOR_KEYS[id - bind])) continue;
        const value = (if (s.kind == .sniplite) changed(cfg, old, id, &tmp) else render(source, id, &tmp)) orelse continue;
        try out.newline(eol);
        try out.add(name_at(id));
        try out.add("=");
        try out.setting(value, false);
        try out.add(eol);
    }
    try out.add(text[s.end..]);
    return out.buf[0..out.len];
}

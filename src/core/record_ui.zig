//
// record_ui.zig
//
// The host owns the capture stream, timers and window. Apply the shared
// toolbar changes before it updates the encoder or redraws the controls.
//

const std = @import("std");
const config = @import("config.zig");
const events = @import("events.zig");
const types = @import("types.zig");
const Rect = types.Rect;
const annotation = @import("annotation.zig");
const draw = @import("draw.zig");
const icons = @import("icons.zig");
const Locale = @import("i18n.zig").Locale;
const ui_style = @import("ui_style.zig");
const UiPalette = ui_style.UiPalette;
const px = ui_style.px;
const float = ui_style.float;
const box = ui_style.box;
const surface = ui_style.surface;
const icon = ui_style.icon;

const Control = enum(i32) { format = 1, fps, audio, cursor, click, timer, start, cancel, mute, pause, discard, stop, copy };
const gif = @backingInt(config.RecFormat.gif);
const mac = @import("builtin").os.tag == .macos;

pub fn init(bar: *Bar, cfg: *const config.Config, as_gif: bool, click_effects: bool) void {
    bar.* = std.mem.zeroes(Bar);
    const format = if (mac and cfg.rec_format == .wmv) .mp4 else cfg.rec_format;
    bar.format = if (as_gif) gif else @backingInt(format);
    const video_fps = config.RECORD_FPS[cfg.rec_fps_index];
    const gif_fps = @min(video_fps, 50);
    bar.fps = if (bar.format == gif) gif_fps else video_fps;
    bar.other_fps = if (bar.format == gif) video_fps else gif_fps;
    bar.audio = cfg.rec_audio & 3;
    bar.cursor = cfg.rec_cursor;
    bar.clicks = click_effects and cfg.rec_click_fx;
    bar.countdown = cfg.rec_countdown;
    bar.saved_countdown = cfg.rec_countdown;
}

// Only a deliberate format change replaces the preferred container. A dedicated
// GIF capture must not silently downgrade the next 60 fps video.
pub fn remember(cfg: *config.Config, bar: *const Bar, click_effects: bool) bool {
    const format: config.RecFormat = if (bar.format_changed and bar.format >= 0 and bar.format <= 2) @fromBackingInt(bar.format) else cfg.rec_format;
    const audio = if (bar.format == 0) bar.audio else cfg.rec_audio;
    const clicks = if (click_effects) bar.clicks else cfg.rec_click_fx;
    var index = cfg.rec_fps_index;
    if (bar.format != gif or bar.fps != @min(config.RECORD_FPS[cfg.rec_fps_index], 50)) {
        for (config.RECORD_FPS, 0..) |fps, i| {
            if (fps == bar.fps) index = i;
        }
    }
    if (cfg.rec_format == format and cfg.rec_fps_index == index and cfg.rec_countdown == bar.countdown and
        cfg.rec_cursor == bar.cursor and cfg.rec_click_fx == clicks and cfg.rec_audio == audio) return false;
    cfg.rec_format = format;
    cfg.rec_fps_index = index;
    cfg.rec_countdown = bar.countdown;
    cfg.rec_cursor = bar.cursor;
    cfg.rec_click_fx = clicks;
    cfg.rec_audio = audio;
    return true;
}

fn visible(bar: *const Bar, id: Control, click_effects: bool) bool {
    return switch (id) {
        .click => click_effects,
        .audio => bar.format == 0,
        .mute => bar.audio != 0,
        else => true,
    };
}

pub fn apply(bar: *Bar, control: i32, counting: bool, click_effects: bool, stream: *events.Stream) bool {
    if (bar.finishing or control < @backingInt(Control.format) or control > @backingInt(Control.copy)) return false;
    const id: Control = @fromBackingInt(control);
    if (counting and id != .cancel and id != .start) return false;
    if (id != .cursor and bar.live != (control >= @backingInt(Control.mute))) return false;

    if (!visible(bar, id, click_effects) or (id == .click and !bar.cursor)) return false;

    // Completing or skipping the countdown is still the same start.
    if (!counting or id != .start) stream.push(.{ .kind = .record, .detail = @intCast(control) });
    switch (id) {
        .format => {
            // MP4 and WMV share the video rate. GIF keeps its own capped rate.
            const was_gif = bar.format == gif;
            bar.format = switch (bar.format) {
                0 => if (mac) gif else @backingInt(config.RecFormat.wmv),
                2 => gif,
                else => 0,
            };
            if (was_gif != (bar.format == gif)) std.mem.swap(i32, &bar.fps, &bar.other_fps);
            bar.format_changed = true;
            bar.hover = 0;
        },
        .fps => {
            bar.fps = for (config.RECORD_FPS) |rate| {
                if (rate > bar.fps and (bar.format != gif or rate <= 50)) break rate;
            } else config.RECORD_FPS[0];
        },
        .audio => bar.audio = (bar.audio + 1) & 3,
        .cursor => bar.cursor = !bar.cursor,
        .click => bar.clicks = !bar.clicks,
        .timer => bar.countdown = if (bar.countdown != 0) 0 else if (bar.saved_countdown != 0) bar.saved_countdown else 3,
        .mute => bar.muted = !bar.muted,
        .pause => bar.paused = !bar.paused,
        .start, .cancel, .discard, .stop, .copy => {},
    }
    return true;
}

// Null pixels measure the bar or hit-test one point. Only a paint call invokes
// native text measurement, so pointer motion stays allocation-free.
pub const Bar = extern struct {
    width: i32,
    height: i32,
    format: i32,
    fps: i32,
    audio: i32,
    seconds: i32,
    countdown: i32,
    hover: i32,
    cursor: bool,
    clicks: bool,
    live: bool,
    paused: bool,
    muted: bool,
    finishing: bool,
    dim_dot: bool,
    audio_lost: bool,
    pressed: i32,
    missing_audio: i32,
    file_bytes: u64,
    other_fps: i32 = 0,
    saved_countdown: i32 = 0,
    format_changed: bool = false,

    pub const Hint = struct {
        text: ?[*:0]const u8 = null,
        center: i32 = 0,
        shortcut: bool = false,
    };

    fn audio_label(l: Locale, audio: i32) []const u8 {
        return l.tr(switch (audio) {
            0 => .rec_aud_off,
            1 => .rec_aud_sys,
            2 => .rec_aud_mic,
            else => .rec_aud_both,
        });
    }

    fn hint(b: *const Bar, id: Control, l: Locale, shortcut: bool) []const u8 {
        return switch (id) {
            .format => if (mac) "MP4 / GIF" else "MP4 / WMV / GIF",
            .fps => "FPS",
            .audio => audio_label(l, b.audio),
            .cursor => l.tr(.record_cursor),
            .click => l.tr(.click_highlight),
            .timer => l.tr(.countdown),
            .start => l.tr(if (shortcut) .start_enter else .start),
            .cancel => l.tr(if (shortcut) .cancel_esc_other else .ui_cancel),
            .mute => if (b.muted) l.tr(.unmute) else l.tr(.mute),
            .pause => if (!shortcut)
                l.tr(if (b.paused) .resume_recording else .pause_recording)
            else
                l.tr(if (b.paused) .rec_resume else .rec_pause),
            .discard => l.tr(.discard_recording),
            .stop => l.tr(.stop_recording),
            .copy => l.tr(.copy),
        };
    }

    fn size_text(buf: []u8, bytes: u64) []const u8 {
        if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "";
        if (bytes < 1024 * 1024) return std.fmt.bufPrint(buf, "{d} KB", .{(bytes + 512) >> 10}) catch "";
        const tenths = ((bytes >> 10) * 10 + 512) >> 10;
        return std.fmt.bufPrint(buf, "{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch "";
    }

    // Left-align a run but keep its baseline centered vertically. Reuse the
    // measured width to place the following run without a second measurement.
    fn label(s: *const draw.Surface, platform: *const types.Platform, scale: f32, x: i32, cy: i32, width: i32, text: []const u8, ink: u32) i32 {
        const measure = platform.text_measure orelse return x;
        var font = types.Font{ .pixel_size = 12 * scale };
        var size = measure(platform.context, &font, text.ptr, text.len);
        if (width <= 0) return x;
        if (size.width > width) {
            font.pixel_size *= float(width) / float(size.width);
            size = measure(platform.context, &font, text.ptr, text.len);
        }
        annotation.render_styled_text(s, platform, x, cy - @divTrunc(size.height, 2), &font, size, text, ink, 255, false, .{});
        return x + size.width;
    }

    fn status(b: *const Bar, s: *const draw.Surface, platform: *const types.Platform, scale: f32, cy: i32, fmt: []const u8, l: Locale, pal: *const UiPalette, starting: bool) void {
        var buf: [128]u8 = undefined;
        if (!b.live) {
            const dims = std.fmt.bufPrint(&buf, "{d}x{d}", .{ b.width, b.height }) catch "";
            _ = label(s, platform, scale, px(10, scale), cy, px(76, scale), dims, pal.ink);
            return;
        }
        const note: u32 = pal.record_note;
        const dot: u32 = if (b.finishing or starting) note else if (b.paused) 0xf5a623 else if (b.dim_dot) 0x6e2628 else 0xff453a;
        draw.draw_disc(s, 15 * scale, float(cy), 4 * scale, dot, 255);
        const x = px(26, scale);
        const end = px(198, scale);
        if (b.finishing or starting) {
            _ = label(s, platform, scale, x, cy, end - x, l.tr(if (starting) .rec_starting else .rec_saving), note);
            return;
        }
        const sec: u32 = @intCast(@max(0, b.seconds));
        const clock = if (sec < 3600)
            std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}", .{ sec / 60, sec % 60 }) catch ""
        else
            std.fmt.bufPrint(&buf, "{d}:{d:0>2}:{d:0>2}", .{ sec / 3600, sec / 60 % 60, sec % 60 }) catch "";
        const sub = label(s, platform, scale, x, cy, end - x, clock, if (b.paused) dot else pal.ink) + px(7, scale);
        var bytes: [32]u8 = undefined;
        const suffix = if (b.paused) l.tr(.rec_paused) else std.fmt.bufPrint(&buf, "{s}  {s}", .{ fmt, size_text(&bytes, b.file_bytes) }) catch "";
        _ = label(s, platform, scale, sub, cy, end - sub, suffix, if (b.paused) dot else note);
    }

    pub fn total_height(b: *const Bar, scale: f32) i32 {
        return px(30, scale) + 2 * px(4, scale) + if (b.missing_audio != 0) px(22, scale) else @as(i32, 0);
    }

    pub fn layout(b: *const Bar, scale: f32, x: i32, y: i32, pixels: ?[*]u32, platform: *const types.Platform, cfg: *const config.Config, click_effects: bool, tip: ?*Hint) i32 {
        const fmt = if (b.format == 1) "GIF" else if (b.format == 2) "WMV" else "MP4";
        const ready = [_]Control{ .format, .fps, .audio, .cursor, .click, .timer, .start, .cancel };
        const live = [_]Control{ .cursor, .mute, .pause, .discard, .stop, .copy };
        const controls: []const Control = if (b.live) &live else &ready;
        const side = px(30, scale);
        const pad = px(4, scale);
        const h = side + 2 * pad;
        const caption = if (b.live) px(188, scale) else px(76, scale);
        var cells: [8]Rect = @splat(.{});
        var sep: [3]i32 = @splat(0);
        var n: usize = 0;
        const l = Locale{ .language = cfg.active_language() };
        var left = pad + px(6, scale) + caption;
        for (controls, 0..) |id, i| {
            if (!visible(b, id, click_effects)) continue;
            if (i == 0 or id == .cursor or id == .start or id == .discard) {
                sep[n] = left + px(4, scale);
                n += 1;
                left += px(9, scale);
            }
            const w = switch (id) {
                .format => px(42, scale),
                .fps => px(50, scale),
                .audio => px(76, scale),
                else => side,
            };
            cells[i] = box(left, pad, w, side);
            if (pixels == null and cells[i].contains(x, y)) return @backingInt(id);
            if (tip) |out| {
                if (b.hover == @backingInt(id) and !b.finishing) {
                    // Locale labels and fixed hints both use static, zero-terminated storage.
                    out.* = .{ .text = @ptrCast(b.hint(id, l, out.shortcut).ptr), .center = left + @divTrunc(w, 2) };
                    return 0;
                }
            }
            left += w;
        }
        const width = left + pad;
        const out = pixels orelse return if (x < 0 and y < 0) width else 0;
        const pal = UiPalette.from_theme(cfg.is_dark());
        const height = b.total_height(scale);
        const s = surface(out[0..@intCast(width * height)], box(0, 0, width, height), pal);
        for (sep[0..n]) |sx| draw.fill_rect(&s, box(sx, px(10, scale), 1, px(18, scale)), pal.sep);
        // The live layout locks the recording parameters before the first frame.
        const starting = b.live and !b.finishing and if (platform.record_state) |state| state() < 0 else false;
        b.status(&s, platform, scale, @divTrunc(h, 2), fmt, l, pal, starting);
        var buf: [256]u8 = undefined;
        if (b.missing_audio != 0) {
            const pattern = l.tr(if (b.audio_lost) .rec_aud_lost else .rec_aud_missing);
            var parts = std.mem.splitSequence(u8, pattern, "%s");
            const msg = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}", .{ parts.next().?, audio_label(l, b.missing_audio), parts.next() orelse "", audio_label(l, b.audio), parts.rest() }) catch "";
            _ = label(&s, platform, scale, pad, h + px(10, scale), width - 2 * pad, msg, pal.record_warning);
        }
        const button = ui_style.Button{ .inset = px(2, scale) };
        for (controls, 0..) |id, i| {
            const r = cells[i];
            if (r.is_empty()) continue;
            const disabled = b.finishing or (id == .pause and starting) or (id == .click and !b.cursor);
            const on = switch (id) {
                .cursor => b.cursor,
                .click => b.clicks,
                .audio => b.audio != 0,
                .mute => !b.muted,
                .pause => b.paused,
                .timer => b.countdown > 0,
                else => false,
            };
            if (!disabled) {
                // Active recording toggles retain their fill even while pressed.
                _ = button.paint(&s, r, pal.button_bg(.{
                    .hovered = b.hover == @backingInt(id),
                    .selected = on,
                    .pressed = !on and b.pressed == b.hover,
                }));
            }
            const ink = if (disabled) pal.disabled_ink else switch (id) {
                .start => pal.ok_green,
                .copy => pal.ok_green,
                .stop => pal.record_stop,
                else => pal.button_ink(false, on),
            };
            const glyph: ?icons.IconKind = switch (id) {
                .cursor => .cursor,
                .start => .play,
                .cancel => .close,
                .mute => if (b.audio == 1) (if (b.muted) .volume_off else .volume) else (if (b.muted) .mic_off else .mic),
                .pause => if (b.paused) .play else .pause,
                .discard => .trash,
                .stop => .stop,
                .copy => .ok,
                else => null,
            };
            if (glyph) |g| {
                icon(&s, r, 18 * scale, g, ink);
                continue;
            }
            const cx = @divTrunc(r.left + r.right, 2);
            const cy = @divTrunc(h, 2);
            if (id == .click) {
                draw.draw_disc(&s, float(cx), float(cy), 3 * scale, ink, 255);
                draw.draw_ellipse(&s, float(cx), float(cy), 7 * scale, 7 * scale, 1.5 * scale, ink, 255);
                continue;
            }
            if (id == .audio) {
                const g: icons.IconKind = switch (b.audio) {
                    0 => .volume_off,
                    2 => .mic,
                    else => .volume,
                };
                icon(&s, box(r.left, r.top, px(25, scale), side), 15 * scale, g, ink);
                _ = label(&s, platform, scale, r.left + px(23, scale), cy, px(50, scale), audio_label(l, b.audio), ink);
                continue;
            }
            const txt: []const u8 = switch (id) {
                .format => fmt,
                .fps => std.fmt.bufPrint(&buf, "{d} fps", .{b.fps}) catch "",
                .timer => std.fmt.bufPrint(&buf, "{d}s", .{b.countdown}) catch "",
                else => unreachable,
            };
            annotation.render_native_text(&s, platform, cx, cy, 12 * scale, false, txt, ink, 255, true);
        }
        return width;
    }
};

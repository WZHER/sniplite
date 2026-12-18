//
// prefs_ui.zig
//
// Shared pixel-exact Preferences canvas renderer and interaction controller
// faithfully replicating original sniplite's preferences_style.inc, ripple.c,
// and preferences_pages.inc across macOS and Windows with zero duplicate UI code.
//

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const draw = @import("draw.zig");
const pixel = @import("pixel.zig");
const config = @import("config.zig");
const i18n = @import("i18n.zig");
const glyphs = @import("prefs_glyphs.zig");
const ui_style = @import("ui_style.zig");

const Rect = types.Rect;
const NavGlyph = glyphs.NavGlyph;

// Scratch space for the ClearType (BGRA) text path: 64K pixels * 4 bytes.
var CLEARTYPE_BUF: [64 * 1024 * 4]u8 = undefined;

pub const RIPPLE_MS: f64 = 320.0;

// OS host action codes returned by mouse clicks on native-action buttons.
pub const HostAction = enum(u32) {
    none = 0,
    open_github = 1,
    open_config_dir = 2,
    open_ini_file = 3,
    check_update = 8,
    choose_save_dir = 9,
    choose_rec_dir = 10,
    choose_config_dir = 11,
    install_update = 12,
    manual_update = 13,
    install_ocr = 14,
    remove_ocr = 15,
    apply_field = 16,
    reset_field = 17,
};

const WidgetKind = enum(u8) {
    nav,
    title,
    heading,
    text,
    checkbox,
    radio,
    combo,
    button,
    hotkey,
    help,
};

const WidgetId = enum(u16) {
    none = 0,
    // Navigation pages 0..9
    nav_general = 10,
    nav_capture = 11,
    nav_pin = 12,
    nav_record = 13,
    nav_picker = 14,
    nav_ocr = 15,
    nav_hotkeys = 16,
    nav_permissions = 17,
    nav_update = 18,
    nav_about = 19,
    // General
    lang_combo = 100,
    theme_combo = 101,
    show_tray = 102,
    autostart = 103,
    open_capture = 104,
    open_cfg_dir = 105,
    open_cfg_ini = 106,
    choose_config_dir = 107,
    // Capture
    also_save = 200,
    save_quiet = 205,
    name_rule = 201,
    app_name = 202,
    exit_ask = 203,
    detect_mode = 204,
    remember_tools = 206,
    uniform_arrow = 207,
    engine_primary = 208,
    engine_gdi = 209,
    choose_save_dir = 210,
    app_title = 211,
    hdr_output = 212,
    image_format = 213,
    // Pin
    pin_top = 300,
    pin_text = 301,
    // Record
    rec_follow = 400,
    rec_custom = 401,
    rec_format = 402,
    rec_fps = 403,
    rec_quality = 404,
    rec_border = 405,
    rec_cursor = 406,
    rec_jump_keys = 407,
    choose_rec_dir = 408,
    rec_rate = 409,
    rec_audio = 410,
    rec_click_fx = 411,
    rec_toolbar = 412,
    // Color Picker
    pick_hex = 500,
    pick_rgb = 501,
    pick_live = 502,
    pick_jump_keys = 503,
    // OCR
    ocr_enabled = 600,
    ocr_table = 601,
    ocr_install,
    ocr_remove,
    // Hotkeys
    hk_slot_0 = 700,
    hk_slot_1 = 701,
    hk_slot_2 = 702,
    hk_slot_3 = 703,
    hk_slot_4 = 704,
    hk_slot_5 = 705,
    hk_slot_6 = 706,
    hk_slot_7 = 707,
    hk_slot_8 = 708,
    hk_slot_9 = 709,
    hk_slot_10 = 710,
    hk_copy,
    hk_save,
    hk_pin,
    hk_ocr,
    hk_ocr_copy,
    hk_long,
    hk_record,
    hk_gif,
    hk_size,
    hk_undo,
    hk_redo,
    hk_all,
    hk_rect,
    hk_ellipse,
    hk_line,
    hk_arrow,
    hk_pen,
    hk_marker,
    hk_mosaic,
    hk_text,
    hk_number,
    hk_spot,
    hk_lens,
    hk_color,
    hk_fullscreen = 740,
    field_apply,
    // Update & About
    upd_check = 900,
    upd_install,
    upd_auto,
    upd_manual,
    about_github = 950,
    restore_defaults = 999,
};

const Widget = struct {
    kind: WidgetKind = .text,
    id: WidgetId = .none,
    rect: Rect = .{},
    label: []const u8 = "",
    value_text: []const u8 = "",
    hint: []const u8 = "",
    glyph: NavGlyph = .general,
    checked: bool = false,
    selected: bool = false,
    enabled: bool = true,
    choices: []const []const u8 = &.{},
    choice_idx: usize = 0,
    in_rail: bool = false,
};

const RippleState = struct {
    active: bool = false,
    widget_id: WidgetId = .none,
    click_x: f32 = 0.0,
    click_y: f32 = 0.0,
    began_ms: f64 = 0.0,
};

// Complete state for the shared custom-drawn Preferences canvas.
pub const PrefsUi = struct {
    active_page: u32 = 0,
    scroll_y: i32 = 0,
    max_scroll: i32 = 0,
    hovered_id: WidgetId = .none,
    hovered_help_idx: i32 = -1,
    open_combo_id: WidgetId = .none,
    hovered_combo_row: i32 = -1,
    recording_hk_slot: i32 = -1,
    temporary: ?*config.TemporaryKeys = null,
    hotkey_conflict: bool = false,
    hotkey_reserved: bool = false,
    editor_labels: [config.EDITOR_COUNT][32]u8 = undefined,
    unavailable_hotkeys: u32 = 0,
    dragging_scroll: bool = false,
    drag_offset: i32 = 0,
    version_label: [96]u8 = undefined,
    choice_labels: [24][]const u8 = undefined,
    choice_count: usize = 0,
    editing_rate: bool = false,
    rate_buf: [8]u8 = @splat(0),
    rate_len: usize = 0,
    config_path: [1024]u8 = @splat(0),
    ripple: RippleState = .{},
    ocr_state: c_int = 0,
    include_permissions_page: bool = (builtin.os.tag == .macos),
    click_effects_available: bool = true,
    last_width: i32 = 740,
    last_height: i32 = 520,
    last_scale: f32 = 1.0,
    permission_rect: Rect = .{},
    field_rect: Rect = .{},
    field: HostAction = .none,
    update: @import("update.zig").State = .{},
    // push() writes each slot before advancing the readable prefix.
    widgets: [96]Widget = undefined,
    widget_count: usize = 0,

    // Scale logical 96-DPI DIP units to physical pixels.
    noinline fn dip(scale: f32, v: f32) i32 {
        return @intFromFloat(@round(v * scale));
    }

    fn rail_width(width: i32, scale: f32) i32 {
        return @min(dip(scale, 146), @max(dip(scale, 84), @divTrunc(width, 4)));
    }

    // Dismiss temporary input modes when the host window loses focus.
    pub fn blur(self: *PrefsUi) void {
        self.open_combo_id = .none;
        self.hovered_id = .none;
        self.hovered_combo_row = -1;
        self.hovered_help_idx = -1;
        self.recording_hk_slot = -1;
        self.dragging_scroll = false;
        self.editing_rate = false;
        self.hotkey_conflict = false;
        self.hotkey_reserved = false;
    }

    // Switch active page and reset scroll/dropdown state.
    pub fn set_page(self: *PrefsUi, page_index: u32) void {
        self.active_page = @min(page_index, 9);
        self.scroll_y = 0;
        self.blur();
    }

    // Initialize the common defaults once, then fill only the fields used by this row.
    noinline fn next_widget(self: *PrefsUi) ?*Widget {
        if (self.widget_count >= self.widgets.len) return null;
        const w = &self.widgets[self.widget_count];
        self.widget_count += 1;
        w.* = .{};
        return w;
    }

    fn push(self: *PrefsUi, fields: anytype) void {
        const w = self.next_widget() orelse return;
        inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |field| {
            @field(w, field) = @field(fields, field);
        }
    }

    // Rebuild the exact 1:1 widget tree for the current page, viewport, and DPI scale.
    pub fn layout(self: *PrefsUi, cfg: *const config.Config, platform: *const types.Platform, width: i32, height: i32, scale: f32) void {
        self.last_width = width;
        self.last_height = height;
        self.last_scale = scale;
        self.widget_count = 0;
        self.permission_rect = .{};
        self.field_rect = .{};
        self.field = .none;

        const locale = i18n.Locale{ .language = cfg.active_language() };
        self.choice_count = 0;
        const rail_w = rail_width(width, scale);
        const nav_pad_x = dip(scale, 6);
        const nav_h = @min(dip(scale, 39), @max(1, @divTrunc(height - dip(scale, 12), if (self.include_permissions_page) @as(i32, 10) else 9)));

        var ny = dip(scale, 6);
        for (0..10) |page| {
            if (page == 7 and !self.include_permissions_page) continue;
            self.push(.{
                .kind = .nav,
                .id = @as(WidgetId, @fromBackingInt(@intCast(@backingInt(WidgetId.nav_general) + page))),
                .rect = Rect{ .left = nav_pad_x, .top = ny, .right = rail_w - nav_pad_x, .bottom = ny + nav_h },
                .label = locale.tr(@fromBackingInt(@intCast(page))),
                .glyph = @as(NavGlyph, @fromBackingInt(@intCast(page))),
                .selected = self.active_page == page,
                .in_rail = true,
            });
            ny += nav_h;
        }

        // Right-hand scrollable paper pane layout matching preferences_pages.inc.
        const pad = dip(scale, 26);
        const x0 = rail_w + pad;
        const pane_w = @max(width - rail_w - pad * 2 - dip(scale, 17), dip(scale, 240));
        const gap = dip(scale, 5);
        const row_h = dip(scale, 31);
        const btn_w = @min(pane_w, dip(scale, 230));
        const split = @min(@divTrunc(pane_w * 46, 100), dip(scale, 230));
        const field_w = @min(pane_w - split, dip(scale, 370));
        var y = dip(scale, 18) - self.scroll_y;

        // Page title (23pt semibold).
        const page_title = locale.tr(@fromBackingInt(@intCast(self.active_page)));
        self.push(.{
            .kind = .title,
            .rect = Rect{ .left = x0, .top = y, .right = x0 + pane_w, .bottom = y + dip(scale, 36) },
            .label = page_title,
        });
        y += dip(scale, 41);

        const output_opts = [_][]const u8{ "SDR", "HDR (PNG)" };
        const image_opts = [_][]const u8{ "PNG", "JPG" };
        const name_opts = [_][]const u8{ "sniplite_yyyy-MM-dd_HH-mm-ss", "sniplite_yyyyMMdd_HHmmss", "Screenshot_yyyy-MM-dd_HH-mm-ss", "Screenshot_yyyyMMdd_HHmmss", "yyyy-MM-dd_HH-mm-ss", "yyyyMMdd_HHmmss", "yyyyMMddHHmmss" };
        const fmt_opts = [_][]const u8{ "MP4 (H.264)", "GIF", "WMV (WMV9)" };
        const fps_opts: [config.RECORD_FPS.len][]const u8 = comptime blk: {
            var opts: [config.RECORD_FPS.len][]const u8 = undefined;
            for (config.RECORD_FPS, 0..) |rate, i| opts[i] = std.fmt.comptimePrint("{d} FPS", .{rate});
            break :blk opts;
        };

        switch (self.active_page) {
            0 => {
                // PG_GENERAL
                y += dip(scale, 12);
                self.add_heading(x0, &y, pane_w, scale, locale.tr(.interface));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .lang_combo, locale.tr(.language), self.languages(locale), @intCast(@backingInt(cfg.language)));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .theme_combo, locale.tr(.theme), self.options(locale, &.{ .ui_auto, .light, .dark }), @intCast(@backingInt(cfg.theme)));

                y += dip(scale, 10);
                self.add_heading(x0, &y, pane_w, scale, locale.tr(.startup));
                self.add_check_help(platform, x0, &y, pane_w, row_h, gap, scale, .show_tray, if (self.include_permissions_page) locale.tr(.show_menu_bar_icon) else locale.tr(.show_tray_icon), cfg.show_tray_icon, if (self.include_permissions_page) locale.tr(.right_click_a_pin_to) else locale.tr(.right_click_a_pin_to_other));
                self.add_check(x0, &y, pane_w, row_h, gap, .autostart, locale.tr(.launch_at_system_login), cfg.autostart);
                self.add_check_help(platform, x0, &y, pane_w, row_h, gap, scale, .open_capture, locale.tr(.start_capture_immediately_when_launched), cfg.open_capture_on_launch, locale.tr(.launch_to_capture_login_starts));

                y += dip(scale, 10);
                self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.configuration), locale.tr(.load_existing_settings_or_copy));
                if (self.config_path[0] != 0) self.add_path(x0, &y, pane_w, row_h, gap, scale, .choose_config_dir, std.mem.sliceTo(&self.config_path, 0), locale);
                self.add_button_pair(x0, &y, pane_w, row_h, gap, scale, .open_cfg_dir, locale.tr(.open_config_folder), .open_cfg_ini, locale.tr(.open_config_file));
            },
            1 => {
                // PG_CAPTURE
                self.add_path(x0, &y, pane_w, row_h, gap, scale, .choose_save_dir, cfg.output_dir(false), locale);
                self.add_check(x0, &y, pane_w, row_h, gap, .also_save, locale.tr(.also_save_to_file_when), cfg.also_save_on_copy);
                self.add_check(x0, &y, pane_w, row_h, gap, .save_quiet, locale.tr(.save_without_dialog), cfg.save_quiet);
                self.add_combo(x0, &y, split, field_w, row_h, gap, .image_format, std.mem.span(i18n.text(cfg.active_language(), .pref_image_format)), &image_opts, @intFromBool(cfg.default_format == .jpeg));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .hdr_output, locale.tr(.hdr_output_mode), &output_opts, @intFromBool(cfg.hdr_output));
                y += dip(scale, 12);
                self.add_heading(x0, &y, pane_w, scale, locale.tr(.file_name));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .name_rule, locale.tr(.file_naming), &name_opts, @intCast(@min(cfg.file_name_rule, 6)));
                self.add_check(x0, &y, split - gap, row_h, gap, .app_name, locale.tr(.prefix_file_name_with), cfg.app_name_prefix);
                y -= row_h + gap;
                self.add_combo(x0, &y, split, field_w, row_h, gap, .app_title, "", self.options(locale, &.{ .app_name, .window_title }), @intCast(cfg.app_title_mode));
                self.widgets[self.widget_count - 1].enabled = cfg.app_name_prefix;

                y += dip(scale, 10);
                self.add_heading(x0, &y, pane_w, scale, locale.tr(.capture_behavior));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .exit_ask, locale.tr(.exit_confirmation), self.options(locale, &.{ .never, .ask_on_esc, .ask_on_right_click, .ask_on_both }), @intCast(@backingInt(cfg.exit_ask)));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .detect_mode, locale.tr(.auto_detection), self.options(locale, &.{ .windows_controls, .whole_windows, .smart_ui_elements }), @intCast(@backingInt(cfg.detect_mode)));
                self.add_check(x0, &y, pane_w, row_h, gap, .remember_tools, locale.tr(.remember_last_annotation_tool_styles), cfg.remember_tools);

                if (!self.include_permissions_page) {
                    y += dip(scale, 10);
                    self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.mode), locale.tr(.use_fast_dxgi_by_default));
                    self.add_radio_pair(x0, &y, pane_w, row_h, gap, scale, .engine_primary, locale.tr(.fast_dxgi), !cfg.capture_gdi, .engine_gdi, locale.tr(.low_memory_gdi), cfg.capture_gdi);
                }
            },
            2 => {
                // PG_PIN
                self.add_check(x0, &y, pane_w, row_h, gap, .pin_top, locale.tr(.keep_pinned_windows_always_on), cfg.pin_always_on_top);
                self.add_check(x0, &y, pane_w, row_h, gap, .pin_text, locale.tr(.allow_pinning_plain_clipboard_text), cfg.pin_text_enabled);
            },
            3 => {
                // PG_RECORD
                self.add_heading(x0, &y, pane_w, scale, locale.tr(.recording_folder));
                self.add_radio(x0, &y, pane_w, row_h, gap, .rec_follow, locale.tr(.follow_screenshot_save_folder), cfg.rec_follow_save_dir);
                self.add_text(x0, &y, pane_w, scale, cfg.output_dir(false));
                self.add_radio(x0, &y, pane_w, row_h, gap, .rec_custom, locale.tr(.use_custom_folder), !cfg.rec_follow_save_dir);

                if (!cfg.rec_follow_save_dir) self.add_path(x0, &y, pane_w, row_h, gap, scale, .choose_rec_dir, cfg.output_dir(true), locale);
                y += dip(scale, 8);
                self.add_combo(x0, &y, split, field_w, row_h, gap, .rec_format, locale.tr(.recording_format), if (self.include_permissions_page) fmt_opts[0..2] else &fmt_opts, @intCast(@backingInt(cfg.rec_format)));
                self.add_combo(x0, &y, split, field_w, row_h, gap, .rec_fps, locale.tr(.frame_rate), if (cfg.rec_format == .gif) fps_opts[0 .. fps_opts.len - 1] else &fps_opts, cfg.frame_rate_index());
                if (cfg.rec_format != .gif) {
                    self.add_combo(x0, &y, split, field_w, row_h, gap, .rec_quality, locale.tr(.quality), self.options(locale, &.{ .ui_auto_other, .compact, .high, .custom_bitrate }), @intCast(@backingInt(cfg.rec_quality)));
                    if (cfg.rec_quality == .custom) {
                        if (!self.editing_rate) {
                            self.rate_len = (std.fmt.bufPrint(&self.rate_buf, "{d}", .{cfg.rec_kbps}) catch unreachable).len;
                        }
                        self.push(.{
                            .kind = .hotkey,
                            .id = .rec_rate,
                            .rect = Rect{ .left = x0 + split, .top = y, .right = x0 + split + field_w, .bottom = y + row_h },
                            .label = locale.tr(.bitrate_kbps),
                            .value_text = if (self.editing_rate and self.rate_len == 0) "100 - 200000" else self.rate_buf[0..self.rate_len],
                            .selected = self.editing_rate,
                        });
                        y += row_h + gap;
                    }
                }
                if (cfg.rec_format == .mp4) {
                    const audio = self.options(locale, &.{ .silent, .system_audio, .microphone, .system_and_microphone });
                    self.add_combo(x0, &y, split, field_w, row_h, gap, .rec_audio, locale.tr(.audio), audio, @intCast(cfg.rec_audio));
                }
                self.add_check(x0, &y, pane_w, row_h, gap, .rec_border, locale.tr(.show_recording_area_border), cfg.rec_border);
                self.add_check(x0, &y, pane_w, row_h, gap, .rec_cursor, locale.tr(.capture_mouse_cursor), cfg.rec_cursor);
                if (cfg.rec_cursor and self.click_effects_available) self.add_check(x0, &y, pane_w, row_h, gap, .rec_click_fx, locale.tr(.highlight_mouse_clicks), cfg.rec_click_fx);
                self.add_check(x0, &y, pane_w, row_h, gap, .rec_toolbar, locale.tr(.show_recording_toolbar), cfg.rec_toolbar);
                y += dip(scale, 4);
                self.add_button(x0, &y, btn_w, row_h, gap, .rec_jump_keys, locale.tr(.set_recording_hotkey));
            },
            4 => {
                // PG_PICKER
                self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.copy_format), locale.tr(.click_to_copy_tab_toggles));
                self.add_radio_pair(x0, &y, pane_w, row_h, gap, scale, .pick_hex, "HEX   #3A4651", cfg.picker_hex_default, .pick_rgb, "RGB   58, 70, 81", !cfg.picker_hex_default);
                y += dip(scale, 6);
                self.add_check(x0, &y, pane_w, row_h, gap, .pick_live, locale.tr(.live_sampling_disable_over_remote), cfg.picker_live);
                y += dip(scale, 4);
                self.add_button(x0, &y, btn_w, row_h, gap, .pick_jump_keys, locale.tr(.set_color_picker_hotkey));
            },
            5 => {
                // PG_OCR
                self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.on_device_ocr_engine), locale.tr(.the_system_reads_text_and));
                self.add_text(x0, &y, pane_w, scale, switch (self.ocr_state) {
                    1, 4 => locale.tr(.ocr_ready),
                    2 => locale.tr(.ocr_downloading),
                    3 => locale.tr(.ocr_failure),
                    else => locale.tr(.ocr_missing),
                });
                y += dip(scale, 6);
                if (self.ocr_state == 1) {
                    self.add_button(x0, &y, btn_w, row_h, gap, .ocr_remove, locale.tr(.ocr_uninstall));
                } else if (self.ocr_state != 2 and self.ocr_state != 4) {
                    self.add_button(x0, &y, btn_w, row_h, gap, .ocr_install, locale.tr(.ocr_get));
                }
                if (self.ocr_state == 1 or self.ocr_state == 4) {
                    y += dip(scale, 6);
                    self.add_check(x0, &y, pane_w, row_h, gap, .ocr_enabled, locale.tr(.enable_ocr_recognition_and_quick), cfg.ocr_enabled);
                    self.add_check(x0, &y, pane_w, row_h, gap, .ocr_table, locale.tr(.preserve_table_columns_automatically_tab), cfg.ocr_preserve_table);
                }
            },
            6 => {
                // PG_HOTKEYS
                self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.global_hotkeys), locale.tr(.click_to_record_esc_or));
                const hk_labels: [config.HOTKEY_COUNT]i18n.StringId = .{ .page_capture, .capture_and_copy, .save_full_screen, .pin_clipboard, .toggle_pins, .color_picker, .record_screen, .ocr_text, .ocr_copy, .long_screenshot, .save_active_window };
                for (0..config.HOTKEY_COUNT + config.EDITOR_COUNT) |row| {
                    // Preserve the 1.x display order without changing persisted slot numbers.
                    const i = switch (row) {
                        9 => 10,
                        10 => 9,
                        else => row,
                    };
                    const global = i < config.HOTKEY_COUNT;
                    if (i == config.HOTKEY_COUNT) {
                        y += dip(scale, 10);
                        self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.in_capture_shortcuts), locale.tr(.can_match_global_hotkeys_esc));
                    }
                    const index = i -| config.HOTKEY_COUNT;
                    const label = if (global)
                        locale.tr(hk_labels[i])
                    else
                        locale.editor_name(@fromBackingInt(@intCast(index + 1)));
                    const shortcut = if (global)
                        cfg.effective_key(self.temporary, i)
                    else
                        cfg.editor_label(@fromBackingInt(@intCast(index + 1)), &self.editor_labels[index]);
                    const selected = self.recording_hk_slot == @as(i32, @intCast(i));
                    const val = if (selected)
                        (if (self.hotkey_conflict) locale.tr(.already_in_use) else if (self.hotkey_reserved) locale.tr(.choose_another_shortcut) else locale.tr(.press_key_esc_clears))
                    else if (shortcut.len == 0 or std.mem.eql(u8, shortcut, "None"))
                        locale.tr(.none)
                    else
                        shortcut;
                    self.push(.{
                        .kind = .hotkey,
                        .id = @as(WidgetId, @fromBackingInt(@intCast(@backingInt(WidgetId.hk_slot_0) + i))),
                        .rect = Rect{ .left = x0 + split, .top = y, .right = x0 + split + @min(dip(scale, 220), field_w), .bottom = y + row_h },
                        .label = label,
                        .value_text = val,
                        .enabled = !global or self.unavailable_hotkeys & (@as(u32, 1) << @intCast(i)) == 0,
                        .selected = selected,
                    });
                    y += row_h + gap;
                }
                y += dip(scale, 8);
                if (!self.include_permissions_page) self.add_check(x0, &y, pane_w, row_h, gap, .hk_fullscreen, locale.tr(.yield_global_hotkeys_while_a), cfg.yield_hotkey_fullscreen);
                self.add_heading_help(platform, x0, &y, pane_w, scale, locale.tr(.yield_apps), locale.tr(.yield_apps_hint));
                const apply_w = dip(scale, 110);
                self.field = .apply_field;
                self.field_rect = .{ .left = x0, .top = y, .right = x0 + pane_w - apply_w - gap, .bottom = y + row_h };
                self.add_button(x0 + pane_w - apply_w, &y, apply_w, row_h, gap, .field_apply, locale.tr(.apply));
                y += dip(scale, 10);
                self.add_heading(x0, &y, pane_w, scale, locale.tr(.p_gestures));
                const gestures = [_]struct { i18n.StringId, []const u8 }{
                    .{ .sc_window, locale.tr(.k_click) },
                    .{ .copy, if (cfg.auto_copy_on_double_click) locale.tr(.k_enter_dbl) else "Enter" },
                    .{ .sc_toolbar_focus, "Tab / Shift+Tab" },
                    .{ .sc_toolbar_activate, locale.tr(.k_enter_space) },
                    .{ .sc_cancel, "Esc" },
                    .{ .sc_pin_edit, locale.tr(.k_space) },
                    .{ .sc_zoom, locale.tr(.k_wheel) },
                    .{ .sc_opacity, locale.tr(.k_ctrl_wheel) },
                    .{ .sc_close, locale.tr(.k_dbl_esc) },
                    .{ .sc_grow, locale.tr(.k_wheel_cap) },
                    .{ .sc_nudge, locale.tr(.k_arrows) },
                    .{ .sc_nudge10, locale.tr(.k_shift_same) },
                };
                for (gestures) |gesture| {
                    var top = y;
                    self.add_text(x0, &top, split - gap, scale, locale.tr(gesture[0]));
                    self.add_text(x0 + split, &y, pane_w - split, scale, gesture[1]);
                }
                self.add_text(x0, &y, pane_w, scale, locale.tr(.shift_constrains_shapes_scroll_to));
            },
            7 => {
                // AppKit owns the permission controls and their live status.
                self.permission_rect = .{
                    .left = x0,
                    .top = y,
                    .right = width - pad,
                    .bottom = height - pad,
                };
            },
            8 => {
                // PG_UPDATE
                self.add_heading_help(platform, x0, &y, pane_w, scale, std.fmt.bufPrint(&self.version_label, "{s}  {s}", .{ locale.tr(.current_version), config.product }) catch config.product, locale.tr(.only_checks_the_latest_version));
                self.add_button_pair(x0, &y, pane_w, row_h, gap, scale, .upd_check, locale.tr(.check_now), .upd_install, locale.tr(.update_now));
                self.widgets[self.widget_count - 2].enabled = !self.update.running();
                self.widgets[self.widget_count - 1].enabled = self.update.ready();
                self.add_text(x0, &y, pane_w, scale, self.update.description(locale));
                self.add_check(x0, &y, pane_w, row_h, gap, .upd_auto, std.mem.span(i18n.text(locale.language, .pref_auto_update)), cfg.auto_update);
                switch (self.update.status) {
                    .network_error, .invalid, .install_error => self.add_button(x0, &y, btn_w, row_h, gap, .upd_manual, locale.tr(.download_manually)),
                    else => {},
                }
            },
            9 => {
                // PG_ABOUT
                self.add_heading_help(platform, x0, &y, pane_w, scale, config.product, locale.tr(.louietang_cohenjikan_and_contributors));
                self.add_text(x0, &y, pane_w, scale, locale.tr(.a_lightweight_fast_screenshot_and));
                self.add_text(x0, &y, pane_w, scale, locale.tr(.license_mit));
                y += dip(scale, 10);
                self.add_button(x0, &y, btn_w, row_h, gap, .about_github, locale.tr(.open_github_repository));
            },
            else => {},
        }

        // Bottom "恢复默认 / Restore Defaults" button matching preferences_pages.inc line 370.
        if (self.active_page <= 6 or self.active_page == 8) {
            y += dip(scale, 16);
            self.add_button(x0, &y, btn_w, row_h, 0, .restore_defaults, locale.tr(.restore_defaults));
        }

        const content_bottom = y + self.scroll_y + pad;
        self.max_scroll = @max(0, content_bottom - height);
        const clipped = std.math.clamp(self.scroll_y, 0, self.max_scroll);
        if (clipped != self.scroll_y) {
            const delta = self.scroll_y - clipped;
            for (self.widgets[0..self.widget_count]) |*widget| {
                if (widget.in_rail) continue;
                widget.rect.top += delta;
                widget.rect.bottom += delta;
            }
            if (!self.field_rect.is_empty()) {
                self.field_rect.top += delta;
                self.field_rect.bottom += delta;
            }
            self.scroll_y = clipped;
        }
    }

    fn add_heading(self: *PrefsUi, x: i32, y: *i32, w: i32, scale: f32, label: []const u8) void {
        const h = dip(scale, 24);
        self.push(.{ .kind = .heading, .rect = Rect{ .left = x, .top = y.*, .right = x + w, .bottom = y.* + h }, .label = label });
        y.* += h + dip(scale, 6);
    }

    fn measure_label_w(platform: *const types.Platform, font: *const types.Font, label: []const u8, scale: f32) i32 {
        if (platform.text_measure) |mfn| {
            return mfn(platform.context, font, label.ptr, label.len).width;
        }
        return dip(scale, @as(f32, @floatFromInt(label.len)) * 8.0);
    }

    fn add_heading_help(self: *PrefsUi, platform: *const types.Platform, x: i32, y: *i32, w: i32, scale: f32, label: []const u8, hint: []const u8) void {
        const h = dip(scale, 24);
        const font_head = types.Font{ .pixel_size = 14.0 * scale, .bold = true, .monospace = false };
        const lw = measure_label_w(platform, &font_head, label, scale);
        const side = dip(scale, 24);
        const hx = x + @min(lw + dip(scale, 6), w - side);
        self.push(.{ .kind = .heading, .rect = Rect{ .left = x, .top = y.*, .right = hx - dip(scale, 2), .bottom = y.* + h }, .label = label });
        self.push(.{
            .kind = .help,
            .rect = Rect{ .left = hx, .top = y.*, .right = hx + side, .bottom = y.* + side },
            .hint = hint,
            .glyph = .help,
        });
        y.* += h + dip(scale, 8);
    }

    fn add_text(self: *PrefsUi, x: i32, y: *i32, w: i32, scale: f32, label: []const u8) void {
        const h = dip(scale, 24);
        self.push(.{ .kind = .text, .rect = Rect{ .left = x, .top = y.*, .right = x + w, .bottom = y.* + h }, .label = label });
        y.* += h + dip(scale, 4);
    }

    fn add_check(self: *PrefsUi, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, id: WidgetId, label: []const u8, checked: bool) void {
        self.push(.{
            .kind = .checkbox,
            .id = id,
            .rect = Rect{ .left = x, .top = y.*, .right = x + w, .bottom = y.* + row_h },
            .label = label,
            .checked = checked,
        });
        y.* += row_h + gap;
    }

    fn add_check_help(self: *PrefsUi, platform: *const types.Platform, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, scale: f32, id: WidgetId, label: []const u8, checked: bool, hint: []const u8) void {
        const side = dip(scale, 24);
        const font_body = types.Font{ .pixel_size = 14.0 * scale, .bold = false, .monospace = false };
        const lw = measure_label_w(platform, &font_body, label, scale);
        const inset = dip(scale, 36);
        const cw = @min(lw + inset + dip(scale, 8), w - side - dip(scale, 4));
        self.push(.{
            .kind = .checkbox,
            .id = id,
            .rect = Rect{ .left = x, .top = y.*, .right = x + cw, .bottom = y.* + row_h },
            .label = label,
            .checked = checked,
        });
        const hx = x + cw + dip(scale, 2);
        self.push(.{
            .kind = .help,
            .rect = Rect{ .left = hx, .top = y.* + @divTrunc(row_h - side, 2), .right = hx + side, .bottom = y.* + @divTrunc(row_h + side, 2) },
            .hint = hint,
            .glyph = .help,
        });
        y.* += row_h + gap;
    }

    fn add_radio(self: *PrefsUi, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, id: WidgetId, label: []const u8, checked: bool) void {
        self.push(.{
            .kind = .radio,
            .id = id,
            .rect = Rect{ .left = x, .top = y.*, .right = x + w, .bottom = y.* + row_h },
            .label = label,
            .checked = checked,
        });
        y.* += row_h + gap;
    }

    fn add_radio_pair(self: *PrefsUi, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, scale: f32, id1: WidgetId, l1: []const u8, c1: bool, id2: WidgetId, l2: []const u8, c2: bool) void {
        const half = @min(@divTrunc(w - dip(scale, 12), 2), dip(scale, 196));
        self.push(.{
            .kind = .radio,
            .id = id1,
            .rect = Rect{ .left = x, .top = y.*, .right = x + half, .bottom = y.* + row_h },
            .label = l1,
            .checked = c1,
        });
        self.push(.{
            .kind = .radio,
            .id = id2,
            .rect = Rect{ .left = x + half + dip(scale, 12), .top = y.*, .right = x + half * 2 + dip(scale, 12), .bottom = y.* + row_h },
            .label = l2,
            .checked = c2,
        });
        y.* += row_h + gap;
    }

    // Widgets retain their choices through painting and input dispatch.
    fn options(self: *PrefsUi, locale: i18n.Locale, labels: []const i18n.StringId) []const []const u8 {
        const first = self.choice_count;
        for (labels) |id| {
            self.choice_labels[self.choice_count] = locale.tr(id);
            self.choice_count += 1;
        }
        return self.choice_labels[first..self.choice_count];
    }

    fn languages(self: *PrefsUi, locale: i18n.Locale) []const []const u8 {
        var names = std.mem.splitScalar(u8, locale.tr(.language_choices), '|');
        while (names.next()) |name| {
            self.choice_labels[self.choice_count] = name;
            self.choice_count += 1;
        }
        return self.choice_labels[0..self.choice_count];
    }

    fn add_combo(self: *PrefsUi, x: i32, y: *i32, split: i32, field_w: i32, row_h: i32, gap: i32, id: WidgetId, label: []const u8, choices: []const []const u8, cur: usize) void {
        const idx = if (choices.len > 0) @min(cur, choices.len - 1) else 0;
        self.push(.{
            .kind = .combo,
            .id = id,
            .rect = Rect{ .left = x + split, .top = y.*, .right = x + split + field_w, .bottom = y.* + row_h },
            .label = label,
            .value_text = if (choices.len > 0) choices[idx] else "",
            .choices = choices,
            .choice_idx = idx,
        });
        y.* += row_h + gap;
    }

    fn add_button(self: *PrefsUi, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, id: WidgetId, label: []const u8) void {
        self.push(.{
            .kind = .button,
            .id = id,
            .rect = Rect{ .left = x, .top = y.*, .right = x + w, .bottom = y.* + row_h },
            .label = label,
        });
        y.* += row_h + gap;
    }

    fn add_path(self: *PrefsUi, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, scale: f32, id: WidgetId, path: []const u8, locale: i18n.Locale) void {
        const bw = dip(scale, 84);
        var left = x;
        if (id == .choose_save_dir) {
            const label_w = dip(scale, 120);
            self.push(.{ .kind = .text, .rect = Rect{ .left = left, .top = y.*, .right = left + label_w, .bottom = y.* + row_h }, .label = locale.tr(.save_folder) });
            left += label_w;
        }
        var area = Rect{ .left = left, .top = y.*, .right = x + w - bw - gap, .bottom = y.* + row_h };
        if (id == .choose_config_dir) {
            self.push(.{ .kind = .text, .rect = area, .label = path });
        } else {
            self.field = if (id == .choose_rec_dir) .choose_rec_dir else .choose_save_dir;
            const apply_w = dip(scale, 100);
            area.right -= apply_w + gap;
            self.field_rect = area;
            var row = y.*;
            self.add_button(area.right + gap, &row, apply_w, row_h, gap, .field_apply, locale.tr(.apply));
        }
        self.add_button(x + w - bw, y, bw, row_h, gap, id, locale.tr(.change));
    }

    fn add_button_pair(self: *PrefsUi, x: i32, y: *i32, w: i32, row_h: i32, gap: i32, scale: f32, id1: WidgetId, l1: []const u8, id2: WidgetId, l2: []const u8) void {
        const bw = @min(@divTrunc(w - dip(scale, 10), 2), dip(scale, 170));
        self.push(.{
            .kind = .button,
            .id = id1,
            .rect = Rect{ .left = x, .top = y.*, .right = x + bw, .bottom = y.* + row_h },
            .label = l1,
        });
        self.push(.{
            .kind = .button,
            .id = id2,
            .rect = Rect{ .left = x + bw + dip(scale, 10), .top = y.*, .right = x + bw * 2 + dip(scale, 10), .bottom = y.* + row_h },
            .label = l2,
        });
        y.* += row_h + gap;
    }

    // Start the exact 320ms expanding ink ripple centered at the click point.
    fn start_ripple(self: *PrefsUi, id: WidgetId, x: i32, y: i32, now_ms: f64) void {
        self.ripple = .{
            .active = true,
            .widget_id = id,
            .click_x = @floatFromInt(x),
            .click_y = @floatFromInt(y),
            .began_ms = now_ms,
        };
    }

    const combo_row_dip = 30;

    fn combo_rows(pop: Rect, scale: f32) ui_style.Rows {
        return .{ .bounds = pop.inflate(-dip(scale, 3)), .height = dip(scale, combo_row_dip) };
    }

    // Compute popup rectangle for an open combo dropdown.
    fn combo_popup_rect(self: *const PrefsUi, w: *const Widget) Rect {
        // Round the full vertical padding independently of the row inset.
        const item_h = dip(self.last_scale, combo_row_dip);
        const total_h = item_h * @as(i32, @intCast(w.choices.len)) + dip(self.last_scale, 6);
        const top = if (w.rect.bottom + total_h <= self.last_height - 4)
            w.rect.bottom + dip(self.last_scale, 2)
        else
            @max(4, w.rect.top - total_h - dip(self.last_scale, 2));
        return .{ .left = w.rect.left, .top = top, .right = w.rect.right, .bottom = top + total_h };
    }

    // Native text controls are on top of the canvas. Hide a covered field
    // without discarding the uncommitted text in the host.
    pub fn native_field_rect(self: *const PrefsUi) Rect {
        const r = self.field_rect;
        if (r.bottom <= 0 or r.top >= self.last_height) return .{};
        if (self.open_combo_id != .none) {
            for (self.widgets[0..self.widget_count]) |*w| {
                if (w.id == self.open_combo_id and !self.combo_popup_rect(w).intersect(r).is_empty()) return .{};
            }
        }
        return r;
    }

    // Hit testing and paint share one scrollbar geometry in physical pixels.
    fn scroll_thumb(self: *const PrefsUi) Rect {
        if (self.max_scroll <= 0) return .{};
        const margin = dip(self.last_scale, 8);
        const track_h = self.last_height - 2 * margin;
        const total = self.last_height + self.max_scroll;
        const h = @max(dip(self.last_scale, 32), @divTrunc(track_h * self.last_height, total));
        const top = margin + @divTrunc((track_h - h) * self.scroll_y, self.max_scroll);
        return .{ .left = self.last_width - dip(self.last_scale, 11), .top = top, .right = self.last_width - dip(self.last_scale, 5), .bottom = top + h };
    }

    fn widget_at(self: *const PrefsUi, x: i32, y: i32) ?usize {
        for (self.widgets[0..self.widget_count], 0..) |*w, i| {
            if (w.rect.contains(x, y)) return i;
        }
        return null;
    }

    pub fn cursor_at(self: *const PrefsUi, x: i32, y: i32) types.Cursor {
        if (self.dragging_scroll or (self.max_scroll > 0 and x >= self.last_width - dip(self.last_scale, 17))) return .arrow;
        if (self.open_combo_id != .none) {
            for (self.widgets[0..self.widget_count]) |*w| {
                if (w.id == self.open_combo_id and self.combo_popup_rect(w).contains(x, y)) return .arrow;
            }
        }
        const w = &self.widgets[self.widget_at(x, y) orelse return .arrow];
        return switch (w.kind) {
            .help => .help,
            .hotkey => if (w.id == .rec_rate) .text else .hand,
            else => .arrow,
        };
    }

    // Handle pointer move, down, up, or scroll wheel; returns optional OS host action.
    pub fn on_mouse(
        self: *PrefsUi,
        cfg: *config.Config,
        kind: types.PointerKind,
        x: i32,
        y: i32,
        wheel_y: f32,
        now_ms: f64,
        out_config_changed: *bool,
    ) HostAction {
        out_config_changed.* = false;

        if (kind == .up) self.dragging_scroll = false;
        if (self.max_scroll > 0 and (self.dragging_scroll or (kind == .down and x >= self.last_width - dip(self.last_scale, 17)))) {
            const thumb = self.scroll_thumb();
            if (kind == .down) {
                self.blur();
                self.dragging_scroll = true;
                self.drag_offset = if (y >= thumb.top and y < thumb.bottom) y - thumb.top else @divTrunc(thumb.height(), 2);
            }
            const margin = dip(self.last_scale, 8);
            const travel = @max(1, self.last_height - 2 * margin - thumb.height());
            const offset = std.math.clamp(y - margin - self.drag_offset, 0, travel);
            self.scroll_y = @divTrunc(offset * self.max_scroll, travel);
            return .none;
        }
        if (kind == .wheel) {
            self.open_combo_id = .none;
            self.hovered_combo_row = -1;
            self.hovered_help_idx = -1;
            const delta: i32 = @intFromFloat(@round(-wheel_y * 24.0 * self.last_scale));
            self.scroll_y = @max(0, @min(self.scroll_y + delta, self.max_scroll));
            return .none;
        }

        // If a dropdown popup is open, intercept hover/click inside it first.
        if (self.open_combo_id != .none) {
            for (self.widgets[0..self.widget_count]) |*w| {
                if (w.id != self.open_combo_id) continue;
                // The owner's second press closes the popup even in a cramped
                // viewport where the list and the field can overlap.
                if (kind == .down and w.rect.contains(x, y)) {
                    self.open_combo_id = .none;
                    self.hovered_combo_row = -1;
                    return .none;
                }
                const pop = self.combo_popup_rect(w);
                if (pop.contains(x, y)) {
                    const row = combo_rows(pop, self.last_scale).index(y);
                    if (row < 0 or row >= @as(i32, @intCast(w.choices.len))) return .none;
                    if (kind == .move) {
                        self.hovered_combo_row = row;
                        return .none;
                    }
                    if (kind == .down) {
                        self.apply_combo_choice(cfg, w.id, @intCast(row));
                        self.open_combo_id = .none;
                        self.hovered_combo_row = -1;
                        out_config_changed.* = true;
                        return .none;
                    }
                } else {
                    self.hovered_combo_row = -1;
                    if (kind == .down) self.open_combo_id = .none;
                }
                break;
            }
        }

        if (kind == .move) {
            self.hovered_id = .none;
            self.hovered_help_idx = -1;
            if (self.widget_at(x, y)) |idx| {
                const w = &self.widgets[idx];
                if (w.kind == .help) self.hovered_help_idx = @intCast(idx) else self.hovered_id = w.id;
            }
            return .none;
        }

        if (kind != .down) return .none;
        self.recording_hk_slot = -1;
        self.hotkey_conflict = false;
        self.hotkey_reserved = false;
        if (self.editing_rate) self.commit_rate(cfg, out_config_changed);

        for (self.widgets[0..self.widget_count], 0..) |*w, idx| {
            if (!w.rect.contains(x, y)) continue;
            if (w.kind == .help) {
                self.hovered_help_idx = @intCast(idx);
                return .none;
            }
            if (w.id == .none or ((w.kind == .button or w.kind == .combo) and !w.enabled)) continue;
            self.hovered_help_idx = -1;

            // Keep feedback local to the clicked control.
            self.start_ripple(w.id, x, y, now_ms);

            switch (w.kind) {
                .nav => {
                    const page = @backingInt(w.id) - @backingInt(WidgetId.nav_general);
                    self.set_page(page);
                    return .none;
                },
                .combo => {
                    self.open_combo_id = w.id;
                    self.hovered_combo_row = -1;
                    return .none;
                },
                .hotkey => {
                    if (w.id == .rec_rate) {
                        self.editing_rate = true;
                        self.rate_len = 0;
                        return .none;
                    }
                    self.recording_hk_slot = @as(i32, @intCast(@backingInt(w.id) - @backingInt(WidgetId.hk_slot_0)));
                    return .none;
                },
                .checkbox, .radio => {
                    self.apply_toggle(cfg, w.id);
                    out_config_changed.* = true;
                    return .none;
                },
                .button => {
                    return self.apply_button(cfg, w.id, out_config_changed);
                },
                else => {},
            }
        }
        return .none;
    }

    // Handle normalized A-Z, 0-9 and function keys while editing a shortcut.
    pub fn on_key(self: *PrefsUi, cfg: *config.Config, key: u32, mods: u32, out_config_changed: *bool) bool {
        out_config_changed.* = false;
        if (self.editing_rate) {
            switch (key) {
                27 => self.editing_rate = false,
                13 => self.commit_rate(cfg, out_config_changed),
                8 => self.rate_len -|= 1,
                '0'...'9', 0x60...0x69 => {
                    if (self.rate_len < 6) {
                        self.rate_buf[self.rate_len] = @intCast('0' + (key & 15));
                        self.rate_len += 1;
                    }
                },
                else => return false,
            }
            return true;
        }
        if (self.recording_hk_slot >= 0) {
            if (key == 0 or (key >= 16 and key <= 18) or key == 91 or key == 92) return false;
            const clear = mods == types.MOD_NONE and (key == 27 or key == 8);
            const slot: usize = @intCast(self.recording_hk_slot);
            self.hotkey_conflict = false;
            self.hotkey_reserved = false;
            if (slot >= config.HOTKEY_COUNT) {
                const index = slot - config.HOTKEY_COUNT;
                if (clear) {
                    cfg.editor_keys[index] = .{};
                } else {
                    const local = config.editor_key(key, mods) orelse {
                        self.hotkey_reserved = true;
                        return true;
                    };
                    for (cfg.editor_keys, 0..) |binding, j| {
                        if (j != index and std.meta.eql(local, binding)) {
                            self.hotkey_conflict = true;
                            return true;
                        }
                    }
                    cfg.editor_keys[index] = local;
                }
            } else {
                const hk = config.Hotkey{ .key = key, .modifiers = mods };
                var buf: [32]u8 = undefined;
                const text = if (clear) "None" else hk.record_global(&buf) orelse {
                    self.hotkey_reserved = true;
                    return true;
                };
                if (!clear) {
                    for (0..config.HOTKEY_COUNT) |i| {
                        // Reject both a current conflict and one that would only
                        // surface on the next launch after an override expires.
                        if (i != slot and (std.mem.eql(u8, cfg.effective_key(self.temporary, i), text) or
                            std.mem.eql(u8, cfg.hotkey_slice(i), text)))
                        {
                            self.hotkey_conflict = true;
                            return true;
                        }
                    }
                }
                if (self.temporary) |keys| keys[slot][0] = 0;
                cfg.set_hotkey(slot, text);
            }
            self.recording_hk_slot = -1;
            out_config_changed.* = true;
            return true;
        }
        if (self.open_combo_id != .none) {
            if (key == 27) {
                self.open_combo_id = .none;
                self.hovered_combo_row = -1;
                return true;
            }
            for (self.widgets[0..self.widget_count]) |*w| {
                if (w.id != self.open_combo_id or w.choices.len == 0) continue;
                const row = if (self.hovered_combo_row < 0) @as(i32, @intCast(w.choice_idx)) else self.hovered_combo_row;
                const last: i32 = @intCast(w.choices.len - 1);
                switch (key) {
                    38 => self.hovered_combo_row = @max(0, row - 1),
                    40 => self.hovered_combo_row = @min(last, row + 1),
                    13 => {
                        self.apply_combo_choice(cfg, w.id, @intCast(@min(last, row)));
                        self.open_combo_id = .none;
                        self.hovered_combo_row = -1;
                        out_config_changed.* = true;
                    },
                    else => return false,
                }
                return true;
            }
        }
        return false;
    }

    pub fn commit_rate(self: *PrefsUi, cfg: *config.Config, changed: *bool) void {
        self.editing_rate = false;
        const n = std.fmt.parseInt(i32, self.rate_buf[0..self.rate_len], 10) catch return;
        if (n >= 100 and n <= 200000) {
            cfg.rec_kbps = n;
            changed.* = true;
        }
    }

    fn apply_toggle(self: *PrefsUi, cfg: *config.Config, id: WidgetId) void {
        _ = self;
        switch (id) {
            .show_tray => cfg.show_tray_icon = !cfg.show_tray_icon,
            .autostart => cfg.autostart = !cfg.autostart,
            .upd_auto => cfg.auto_update = !cfg.auto_update,
            .open_capture => cfg.open_capture_on_launch = !cfg.open_capture_on_launch,
            .also_save => cfg.also_save_on_copy = !cfg.also_save_on_copy,
            .save_quiet => cfg.save_quiet = !cfg.save_quiet,
            .app_name => cfg.app_name_prefix = !cfg.app_name_prefix,
            .remember_tools => cfg.remember_tools = !cfg.remember_tools,
            .uniform_arrow => cfg.uniform_arrow = !cfg.uniform_arrow,
            .engine_primary => cfg.capture_gdi = false,
            .engine_gdi => cfg.capture_gdi = true,
            .pin_top => cfg.pin_always_on_top = !cfg.pin_always_on_top,
            .pin_text => cfg.pin_text_enabled = !cfg.pin_text_enabled,
            .rec_follow => cfg.rec_follow_save_dir = true,
            .rec_custom => cfg.rec_follow_save_dir = false,
            .rec_border => cfg.rec_border = !cfg.rec_border,
            .rec_cursor => cfg.rec_cursor = !cfg.rec_cursor,
            .rec_click_fx => cfg.rec_click_fx = !cfg.rec_click_fx,
            .rec_toolbar => cfg.rec_toolbar = !cfg.rec_toolbar,
            .pick_hex => cfg.picker_hex_default = true,
            .pick_rgb => cfg.picker_hex_default = false,
            .pick_live => cfg.picker_live = !cfg.picker_live,
            .ocr_enabled => cfg.ocr_enabled = !cfg.ocr_enabled,
            .ocr_table => cfg.ocr_preserve_table = !cfg.ocr_preserve_table,
            .hk_fullscreen => cfg.yield_hotkey_fullscreen = !cfg.yield_hotkey_fullscreen,
            else => {},
        }
    }

    fn apply_combo_choice(self: *PrefsUi, cfg: *config.Config, id: WidgetId, idx: usize) void {
        _ = self;
        switch (id) {
            .lang_combo => cfg.language = i18n.language(idx),
            .theme_combo => cfg.theme = @fromBackingInt(@intCast(@as(i32, @intCast(@min(idx, 2))))),
            .name_rule => cfg.file_name_rule = @intCast(@min(idx, 6)),
            .app_title => cfg.app_title_mode = @intCast(@min(idx, 1)),
            .hdr_output => cfg.hdr_output = idx == 1,
            .image_format => cfg.default_format = if (idx == 1) .jpeg else .png,
            .exit_ask => cfg.exit_ask = @fromBackingInt(@intCast(@as(i32, @intCast(@min(idx, 3))))),
            .detect_mode => cfg.detect_mode = @fromBackingInt(@intCast(@as(i32, @intCast(@min(idx, 2))))),
            .rec_format => cfg.rec_format = if (idx == 1) .gif else if (idx == 2) .wmv else .mp4,
            .rec_audio => cfg.rec_audio = @intCast(@min(idx, 3)),
            .rec_fps => cfg.rec_fps_index = @min(idx, config.RECORD_FPS.len - 1),
            .rec_quality => cfg.rec_quality = @fromBackingInt(@intCast(@as(i32, @intCast(@min(idx, 3))))),
            else => {},
        }
    }

    fn apply_button(self: *PrefsUi, cfg: *config.Config, id: WidgetId, out_changed: *bool) HostAction {
        switch (id) {
            .choose_save_dir => return .choose_save_dir,
            .choose_rec_dir => return .choose_rec_dir,
            .choose_config_dir => return .choose_config_dir,
            .open_cfg_dir => return .open_config_dir,
            .open_cfg_ini => return .open_ini_file,
            .rec_jump_keys, .pick_jump_keys => {
                self.set_page(6);
                self.recording_hk_slot = if (id == .rec_jump_keys) @backingInt(config.HotkeySlot.record) else @backingInt(config.HotkeySlot.color_pick);
                return .none;
            },
            .upd_check => return .check_update,
            .upd_install => return .install_update,
            .ocr_install => return .install_ocr,
            .ocr_remove => return .remove_ocr,
            .upd_manual => return .manual_update,
            .about_github => return .open_github,
            .field_apply => return .apply_field,
            .restore_defaults => {
                cfg.restore_page_defaults(self.active_page);
                out_changed.* = true;
                if (self.active_page == 6) {
                    if (self.temporary) |keys| @memset(keys, @splat(0));
                }
                return if (self.field != .none) .reset_field else .none;
            },
            else => return .none,
        }
    }

    // Render the entire Preferences window into a top-down BGRA buffer.
    // Returns true if a 320ms ink ripple is still animating and needs another frame.
    pub fn render(
        self: *PrefsUi,
        cfg: *const config.Config,
        platform: *const types.Platform,
        out_bgra: [*]u32,
        width: i32,
        height: i32,
        scale: f32,
        now_ms: f64,
    ) bool {
        return self.render_frame(cfg, platform, out_bgra, width, height, scale, now_ms, null);
    }

    // A timer tick can repaint only the animated widget on the previous frame.
    // All input, size and theme changes still request a complete layout.
    pub fn render_frame(
        self: *PrefsUi,
        cfg: *const config.Config,
        platform: *const types.Platform,
        out_bgra: [*]u32,
        width: i32,
        height: i32,
        scale: f32,
        now_ms: f64,
        pulse: ?*Rect,
    ) bool {
        if (width <= 0 or height <= 0) return false;
        const full = Rect{ .right = width, .bottom = height };
        var clip = full;
        if (pulse) |dirty| {
            if (self.ripple.active and self.last_width == width and self.last_height == height and self.last_scale == scale) {
                for (self.widgets[0..self.widget_count]) |w| {
                    if (w.id == self.ripple.widget_id) {
                        clip = w.rect.intersect(full);
                        break;
                    }
                }
            }
            dirty.* = clip;
        }
        if (std.meta.eql(clip, full)) self.layout(cfg, platform, width, height, scale);

        const pal = ui_style.PrefPalette.from_theme(cfg.is_dark());
        const rail_w = rail_width(width, scale);
        const surf = draw.Surface{ .pixels = out_bgra, .stride = width, .clip = clip };

        // 1. Fill left rail (#F4F5F4 / #1B1C1C) and right paper (#FFFFFF / #222323).
        draw.fill_rect(&surf, .{ .left = 0, .top = 0, .right = rail_w, .bottom = height }, pal.rail);
        draw.fill_rect(&surf, .{ .left = rail_w, .top = 0, .right = width, .bottom = height }, pal.paper);

        // Check active 320ms ink ripple progress.
        var ripple_still_running = false;
        var ripple_progress: f64 = 1.0;
        if (self.ripple.active) {
            const p = (now_ms - self.ripple.began_ms) / RIPPLE_MS;
            if (p >= 0.0 and p < 1.0) {
                ripple_progress = p;
                ripple_still_running = true;
            } else {
                self.ripple.active = false;
            }
        }

        const font_body = types.Font{ .pixel_size = 14.0 * scale, .bold = false, .monospace = false };
        const font_head = types.Font{ .pixel_size = 14.0 * scale, .bold = true, .monospace = false };
        const font_title = types.Font{ .pixel_size = 23.0 * scale, .bold = true, .monospace = false };

        const pad = dip(scale, 26);
        const x0 = rail_w + pad;
        const pane_surf = draw.Surface{
            .pixels = out_bgra,
            .stride = width,
            .clip = clip.intersect(.{ .left = rail_w, .top = 0, .right = width, .bottom = height }),
        };

        // 2. Render all laid-out widgets (rail + right paper pane).
        const button = ui_style.Button{ .inset = dip(scale, 1), .radius = 6.0 * scale };
        const field = ui_style.Button{ .radius = 5.0 * scale };
        if (!self.field_rect.is_empty()) {
            _ = field.paint(&pane_surf, self.field_rect, pal.field);
        }
        for (self.widgets[0..self.widget_count], 0..) |*w, idx| {
            if (w.rect.intersect(clip).is_empty()) continue;
            const target = if (w.in_rail) &surf else &pane_surf;
            const is_hover = (w.id != .none and w.id == self.hovered_id);
            const has_ripple = (ripple_still_running and w.id != .none and w.id == self.ripple.widget_id);

            switch (w.kind) {
                .nav => {
                    const bg = if (w.selected) pal.selected else if (is_hover) pal.rail_hover else null;
                    const face = button.paint(target, w.rect, bg);
                    if (has_ripple) {
                        self.paint_ripple(target, face, pal.ink, ripple_progress, scale);
                    }
                    // Exact alignment from preferences_style.inc: left=10, icon=19x19, text at left+27.
                    const icon_side = dip(scale, 19);
                    const ix = face.left + dip(scale, 10);
                    const iy = @divTrunc(face.top + face.bottom - icon_side, 2);
                    glyphs.draw_nav_glyph(target, w.glyph, .{ .left = ix, .top = iy, .right = ix + icon_side, .bottom = iy + icon_side }, pal.ink);
                    if (w.id == .nav_update and self.update.ready() and !w.selected) {
                        draw.draw_disc(target, @floatFromInt(face.right - dip(scale, 13)), @floatFromInt(@divTrunc(face.top + face.bottom, 2)), 3 * scale, pal.ink, 255);
                    }
                    draw_text_aligned(target, platform, if (w.selected) &font_head else &font_body, w.label, .{
                        .left = ix + dip(scale, 27),
                        .top = face.top,
                        .right = face.right - dip(scale, 6),
                        .bottom = face.bottom,
                    }, pal.ink, false);
                },
                .title => {
                    draw_text_aligned(target, platform, &font_title, w.label, w.rect, pal.ink, false);
                },
                .heading => {
                    draw_text_aligned(target, platform, &font_head, w.label, w.rect, pal.ink, false);
                },
                .text => {
                    draw_text_aligned(target, platform, &font_body, w.label, w.rect, pal.muted, false);
                },
                .checkbox, .radio => {
                    const face = button.paint(target, w.rect, if (is_hover) pal.paper_hover else null);
                    const bg = if (is_hover) pal.paper_hover else pal.paper;
                    if (has_ripple) {
                        self.paint_ripple(target, face, pal.ink, ripple_progress, scale);
                    }
                    const side = dip(scale, 16);
                    const mx = face.left + dip(scale, 8);
                    const my = @divTrunc(face.top + face.bottom - side, 2);
                    glyphs.draw_selection_mark(target, .{ .left = mx, .top = my, .right = mx + side, .bottom = my + side }, w.kind == .radio, w.checked, pal.ink, pal.muted, bg);
                    draw_text_aligned(target, platform, &font_body, w.label, .{
                        .left = mx + side + dip(scale, 9),
                        .top = face.top,
                        .right = face.right - dip(scale, 4),
                        .bottom = face.bottom,
                    }, pal.ink, false);
                },
                .button => {
                    const face = button.paint(target, w.rect, pal.field_bg(is_hover and w.enabled));
                    if (has_ripple) {
                        self.paint_ripple(target, face, pal.ink, ripple_progress, scale);
                    }
                    draw_text_aligned(target, platform, &font_body, w.label, face, if (w.enabled) pal.ink else pal.disabled_ink, true);
                },
                .combo => {
                    // Left label
                    draw_text_aligned(target, platform, &font_body, w.label, .{
                        .left = x0,
                        .top = w.rect.top,
                        .right = w.rect.left - dip(scale, 8),
                        .bottom = w.rect.bottom,
                    }, pal.ink, false);
                    // Right flat rounded dropdown face matching combo_face() in preferences_style.inc
                    const bg = pal.field_bg(w.enabled and (is_hover or self.open_combo_id == w.id));
                    _ = field.paint(target, w.rect, bg);
                    if (has_ripple) {
                        self.paint_ripple(target, w.rect, pal.ink, ripple_progress, scale);
                    }
                    draw_text_aligned(target, platform, &font_body, w.value_text, .{
                        .left = w.rect.left + dip(scale, 10),
                        .top = w.rect.top,
                        .right = w.rect.right - dip(scale, 24),
                        .bottom = w.rect.bottom,
                    }, if (w.enabled) pal.ink else pal.muted, false);
                    // Crisp chevron arrow
                    const cx: f32 = @floatFromInt(w.rect.right - dip(scale, 14));
                    const cy: f32 = @floatFromInt(@divTrunc(w.rect.top + w.rect.bottom, 2));
                    const d = @max(3.5 * scale, 3.0);
                    const chev = [_]f32{ cx - d, cy - d * 0.5, cx, cy + d * 0.5, cx + d, cy - d * 0.5 };
                    draw.draw_polyline(target, &chev, @max(1.2 * scale, 1.1), pal.ink, 255, false);
                },
                .hotkey => {
                    draw_text_aligned(target, platform, &font_body, w.label, .{
                        .left = x0,
                        .top = w.rect.top,
                        .right = w.rect.left - dip(scale, 8),
                        .bottom = w.rect.bottom,
                    }, pal.ink, false);
                    const bg = if (w.selected) pal.selected else pal.field_bg(is_hover);
                    _ = field.paint(target, w.rect, bg);
                    if (has_ripple) {
                        self.paint_ripple(target, w.rect, pal.ink, ripple_progress, scale);
                    }
                    draw_text_aligned(target, platform, &font_body, w.value_text, w.rect, if (w.enabled or w.selected) pal.ink else 0xDA4949, true);
                },
                .help => {
                    const hot = (self.hovered_help_idx == @as(i32, @intCast(idx)));
                    if (hot) {
                        draw.fill_rounded_rect(target, w.rect, @as(f32, @floatFromInt(w.rect.height())) * 0.5, pal.selected, 255);
                    }
                    const side = dip(scale, 19);
                    const gx = @divTrunc(w.rect.left + w.rect.right - side, 2);
                    const gy = @divTrunc(w.rect.top + w.rect.bottom - side, 2);
                    glyphs.draw_nav_glyph(target, .help, .{ .left = gx, .top = gy, .right = gx + side, .bottom = gy + side }, if (hot) pal.ink else pal.muted);
                },
            }
        }

        // Draw subtle scrollbar indicator if content overflows vertically.
        if (self.max_scroll > 0) {
            draw.fill_rounded_rect(&surf, self.scroll_thumb(), 3.0 * scale, if (self.dragging_scroll) pal.thumb_drag else pal.thumb, 255);
        }

        // 3. Draw active Combo popup menu on top of everything.
        if (self.open_combo_id != .none) {
            for (self.widgets[0..self.widget_count]) |*w| {
                if (w.id != self.open_combo_id) continue;
                const pop = self.combo_popup_rect(w);
                if (pop.intersect(clip).is_empty()) break;
                draw.fill_rounded_rect(&surf, pop, 6.0 * scale, pal.paper, 255);
                draw.draw_frame(&surf, pop, @max(dip(scale, 1), 1), pal.popup_edge, 255);
                const rows = combo_rows(pop, scale);
                for (w.choices, 0..) |choice, ci| {
                    const row_r = rows.item(@intCast(ci));
                    if (if (self.hovered_combo_row >= 0) self.hovered_combo_row == ci else ci == w.choice_idx) {
                        draw.fill_rounded_rect(&surf, row_r, 4.0 * scale, pal.selected, 255);
                    }
                    draw_text_aligned(&surf, platform, &font_body, choice, .{
                        .left = row_r.left + dip(scale, 8),
                        .top = row_r.top,
                        .right = row_r.right - dip(scale, 6),
                        .bottom = row_r.bottom,
                    }, pal.ink, false);
                }
                break;
            }
        }

        // 4. Draw floating help tooltip when hovering a '?' icon.
        if (self.hovered_help_idx >= 0 and self.hovered_help_idx < @as(i32, @intCast(self.widget_count))) {
            const hw = &self.widgets[@intCast(self.hovered_help_idx)];
            if (hw.hint.len > 0) {
                const tw = @min(measure_label_w(platform, &font_body, hw.hint, scale) + dip(scale, 22), width - rail_w - dip(scale, 24));
                const th = dip(scale, 34);
                const tx = @max(rail_w + dip(scale, 8), @min(hw.rect.left - tw + hw.rect.width(), width - tw - dip(scale, 10)));
                // Keep the hint clear of the native editor above the canvas.
                const below = hw.rect.bottom + dip(scale, 4);
                const over_edit = !self.field_rect.is_empty() and below < self.field_rect.bottom and below + th > self.field_rect.top;
                const ty = if (below + th < height and !over_edit) below else @max(0, hw.rect.top - th - dip(scale, 4));
                const tip_r = Rect{ .left = tx, .top = ty, .right = tx + tw, .bottom = ty + th };
                draw.fill_rounded_rect(&surf, tip_r, 5.0 * scale, pal.tip_bg, 245);
                draw_text_aligned(&surf, platform, &font_body, hw.hint, .{
                    .left = tip_r.left + dip(scale, 10),
                    .top = tip_r.top,
                    .right = tip_r.right - dip(scale, 10),
                    .bottom = tip_r.bottom,
                }, 0xF5F5F5, false);
            }
        }

        return ripple_still_running;
    }

    // Paint the exact 320ms expanding clipped ink wave from preferences_style.inc ink_wave().
    fn paint_ripple(self: *const PrefsUi, surf: *const draw.Surface, box: Rect, ink_rgb: u32, progress: f64, scale: f32) void {
        const left = 1.0 - progress;
        const alpha: u8 = @intFromFloat(@round(42.0 * left));
        const dx_l = self.ripple.click_x - @as(f32, @floatFromInt(box.left));
        const dx_r = @as(f32, @floatFromInt(box.right)) - self.ripple.click_x;
        const dy_t = self.ripple.click_y - @as(f32, @floatFromInt(box.top));
        const dy_b = @as(f32, @floatFromInt(box.bottom)) - self.ripple.click_y;
        const dx = @max(dx_l, dx_r);
        const dy = @max(dy_t, dy_b);
        const max_r = @sqrt(dx * dx + dy * dy);
        const radius: f32 = 1.0 + max_r * @as(f32, @floatCast(1.0 - left * left));
        glyphs.draw_clipped_ripple(surf, box, dip(scale, 1), 6.0 * scale, self.ripple.click_x, self.ripple.click_y, radius, ink_rgb, alpha);
    }
};

// Rasterize UTF-8 label vertically centered (and optionally horizontally centered) inside box.
fn draw_text_aligned(
    surf: *const draw.Surface,
    platform: *const types.Platform,
    font: *const types.Font,
    text: []const u8,
    box: Rect,
    color_rgb: u32,
    center_x: bool,
) void {
    if (text.len == 0 or box.intersect(surf.clip).is_empty()) return;
    const measure_fn = platform.text_measure orelse return;
    const rast_fn = platform.text_rasterize orelse return;

    var label = text;
    var sz = measure_fn(platform.context, font, label.ptr, label.len);
    // Keep the filename and its nearest directories visible on long paths.
    var compact: [1028]u8 = undefined;
    if (sz.width > box.width() and text.len <= 1024 and (text[0] == '/' or text[0] == '\\' or (text.len > 1 and text[1] == ':'))) {
        const dots = "…";
        @memcpy(compact[0..dots.len], dots);
        var lo: usize = 0;
        var hi = text.len;
        const room = box.width() - measure_fn(platform.context, font, dots, dots.len).width;
        while (lo < hi) {
            var mid = (lo + hi) / 2;
            while (mid > lo and text[mid] & 0xc0 == 0x80) mid -= 1;
            if (measure_fn(platform.context, font, text[mid..].ptr, text.len - mid).width <= room) {
                hi = mid;
            } else {
                lo = mid + 1;
                while (lo < hi and text[lo] & 0xc0 == 0x80) lo += 1;
            }
        }
        @memcpy(compact[dots.len..][0 .. text.len - lo], text[lo..]);
        label = compact[0 .. dots.len + text.len - lo];
        sz = measure_fn(platform.context, font, label.ptr, label.len);
    }
    const max_w = @min(sz.width, @max(box.width(), 1));
    const max_h = @min(sz.height, @max(box.height(), 1));
    if (max_w <= 0 or max_h <= 0) return;

    var alpha_buf: [64 * 1024]u8 = undefined;
    const needed: usize = @intCast(max_w * max_h);
    if (needed > alpha_buf.len) return;
    @memset(alpha_buf[0..needed], 0);
    rast_fn(platform.context, font, label.ptr, label.len, &alpha_buf, max_w, max_h, max_w);

    const tx = if (center_x) @divTrunc(box.left + box.right - max_w, 2) else box.left;
    const ty = @divTrunc(box.top + box.bottom - max_h, 2);
    // ClearType path: GDI renders subpixel-antialiased text when the surface
    // background is known. Sample the background behind the label first.
    if (platform.text_rasterize_bgra) |bgra_fn| {
        if (needed * 4 <= CLEARTYPE_BUF.len) {
            const ct_buf: [*]u8 = @ptrCast(&CLEARTYPE_BUF);
            const bgx = @max(surf.clip.left, @min(tx - 1, surf.clip.right - 1));
            const bgy = std.math.clamp(ty, surf.clip.top, surf.clip.bottom - 1);
            const bg_rgb = surf.pixel_ptr(bgx, bgy)[0] & 0x00FFFFFF;
            const ct_stride = max_w * 4;
            if (bgra_fn(platform.context, font, label.ptr, label.len, bg_rgb, color_rgb, ct_buf, max_w, max_h, ct_stride)) {
                draw.draw_bgra_alpha(surf, tx, ty, ct_buf, max_w, max_h, ct_stride, 255);
                return;
            }
        }
    }
    draw.draw_alpha_mask(surf, tx, ty, &alpha_buf, max_w, max_h, max_w, color_rgb, 255);
}

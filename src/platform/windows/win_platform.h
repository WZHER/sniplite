/*
 * win_platform.h
 *
 * Internal declarations shared across the Win32 C11 platform backend.
 */

#ifndef SNIP_WIN_PLATFORM_H
#define SNIP_WIN_PLATFORM_H

#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>
#include "snip_core.h"

/* Null-terminated conversions return units including the terminator, or zero. */
int win_wide(const char *text, wchar_t *dst, int capacity);
int win_utf8(const wchar_t *text, char *dst, int capacity);

/* The caller keeps the converted text for the duration of the Win32 call.
 * Neither shared translation buffers nor window-owned pointers are retained. */
const char *snip_core_win_label(uint32_t lang, unsigned label_id);
typedef wchar_t win_label_t[160];
const wchar_t *win_label(win_label_t dst, unsigned label_id);
BOOL win_append_menu(HMENU menu, UINT flags, UINT_PTR id, unsigned label_id);
const wchar_t *win_ui_face(void);
const wchar_t *win_text_face(const wchar_t *text, size_t count);
HFONT win_content_font(const WCHAR *face, UINT dpi);
void win_notice_clear(void);
bool win_notice_pending(void);
bool win_ocr_visible(void);
void win_notice_at(POINT at, const WCHAR *text, UINT duration_ms);
void win_notice(const WCHAR *text, UINT duration_ms);
void win_ocr_notice(const WCHAR *text, UINT duration_ms);
void win_notice_recorded(const WCHAR *title, const WCHAR *path, const RECT *work, bool audio_warning);
void win_notice_anchor(void);
bool win_capture_stem(wchar_t *out);
int win_capture_folder(wchar_t *path, const char *folder);
bool win_name_taken(const WCHAR *path, DWORD error);
uint32_t win_system_language(void);

#define BAND_HEIGHT 64
#define WM_OCR_INSTALLED (WM_APP + 41)
#define WM_OCR_READY (WM_APP + 12)
#define WM_UPDATE_READY (WM_APP + 14)

/* Retained layer state stored per display on Windows. */
typedef struct {
    bool visible;
    bool prev_visible;
    bool is_solid;
    bool dirty;
    uint8_t opacity;
    uint32_t solid_bgra;
    snip_rect_t frame;
    snip_rect_t prev_frame;
    snip_rect_t dirty_rect;
    uint32_t *pixels;
    int32_t width;
    int32_t height;
} win_layer_t;

/* Per-monitor capture and overlay window state on Windows. */
typedef struct {
    HMONITOR monitor;
    RECT monitor_rect;
    float scale_factor;
    int32_t pixel_width;
    int32_t pixel_height;
    struct win_scene *scene;
    HBITMAP screen_dib;
    HBITMAP editor_dib;
    uint32_t *screen_pixels;
    int32_t screen_stride;
    struct ID3D11Texture2D *staging;
    struct IDXGIOutputDuplication *held;
    struct ID3D11Texture2D *desktop;
    struct ID3D11Texture2D *probe;
    RECT sample;
    struct ID3D11DeviceContext *reader;
    HMODULE d3d;
    uint16_t *hdr_pixels;
    uint32_t *back_pixels;
    HDC back_dc;
    HBITMAP back_dib;
    snip_rect_t patches[96];
    unsigned patch_count;
    HWND overlay_hwnd;
    int32_t display_index;
    wchar_t high_surrogate;
    bool dragging, staged, primed, text_input, composing, read_failed, masked_probe;
    snip_point_t corners[4];
    bool rotated;
    win_layer_t layers[SNIP_LAYER_COUNT];
} win_display_slot_t;

struct ID3D11Device;
struct win_present *win_present_open(struct ID3D11Device *);
struct win_present *win_present_ref(struct win_present *);
void win_present_release(struct win_present *);
bool win_scene_commit(struct win_scene *);
bool win_scene_previewing(const struct win_scene *);
struct win_scene *win_scene_prepare(struct win_present *, struct win_scene *, int, int);
struct win_scene *win_scene_preview(struct win_present *, int, int, HWND, snip_rect_t);
bool win_scene_freeze(struct win_scene *, struct ID3D11DeviceContext *, struct ID3D11Texture2D *, int, int);
bool win_scene_close(struct win_scene **, bool reuse);
bool win_scene_present(win_display_slot_t *);
void win_queue_pixels(win_display_slot_t *);
bool win_finish_probe(win_display_slot_t *);
void win_preview_selection(win_display_slot_t *);
bool win_read_pixels(win_display_slot_t *);

/* Global state for the Windows platform backend. */
typedef struct {
    HINSTANCE instance;
    HWND daemon_hwnd;
    int32_t display_count;
    int32_t captured_count;
    bool first_frame, refresh_gpu;
    struct { HWND hwnd; struct win_scene *scene; } shades[SNIP_MAX_DISPLAYS];
    int shade_count;
    bool transient;
    struct {
        double start, grab, ready, painted, focused;
    } first, last;
    HWND picker_popup;
    win_display_slot_t slots[SNIP_MAX_DISPLAYS];
    RECT snap_windows[SNIP_MAX_SNAP_RECTS * 2];
    HWND snap_handles[SNIP_MAX_SNAP_RECTS * 2];
    int32_t snap_mode;
    int32_t snap_count;
    HWND *pin_windows;
    int32_t pin_count, pin_capacity;
    bool pins_hidden;
    HWND prefs_hwnd;
    wchar_t *capture_path; // Selected output of a waiting command, if any.
    struct win_ocr_job *ocr_job;
    bool ocr_downloading, ocr_delivering;
    LARGE_INTEGER qpc_freq;
} win_context_t;

/* Each bar and the magnifier has a dedicated core surface. Multiple
 * displays can retain different frames, so they keep independent copies. */
static inline bool win_borrowed_layer(const win_context_t *win, int32_t kind) {
    return kind == SNIP_LAYER_CANVAS ||
           (win->display_count == 1 && kind >= SNIP_LAYER_TOOLBAR && kind <= SNIP_LAYER_MAGNIFIER);
}

HBITMAP win_bitmap(int width, int height, uint32_t **pixels);
void win_copy_opaque(uint32_t *dst, const uint32_t *src, size_t count);
static inline void win_opaque(uint32_t *p, size_t count) {
    win_copy_opaque(p, p, count);
}

/* Monitor capture and DWM window snap functions (win_capture.c). */
float win_monitor_scale(HMONITOR monitor);
double win_now_ms(void *ctx);
void win_capture_set_fast(bool fast);
void win_capture_changed(void);
void win_capture_shutdown(void);
bool win_capture_begin(void *ctx, snip_display_list_t *out_displays);
bool win_capture_read(void *ctx, int32_t display, snip_rect_t rect, uint32_t *pixels);
bool win_picker_sample(void *ctx, int32_t display, snip_rect_t rect, uint32_t *pixels);
bool win_capture_map_cpu(void *ctx, int32_t display_index, snip_display_t *display);
void win_capture_end(void *ctx);
bool win_foreground_bounds(HWND prefs, RECT *bounds);
void win_snap_query_async(void *ctx,
                          int32_t display_index,
                          snip_point_t point,
                          snip_snap_callback_t callback,
                          void *user_data);

/* Overlay window creation and retained layer compositing (win_compositor.c). */
bool win_exclude_from_capture(HWND hwnd);
#define OVERLAY_CLASS L"sniplite_next.overlay"
bool win_overlay_register_class(HINSTANCE instance);
void win_overlay_prepare(HINSTANCE instance);
void win_overlay_stage(win_display_slot_t *slot);
void win_overlay_prime(const RECT *bounds, int n, HWND *windows);
void win_overlay_release(win_display_slot_t *slot);
bool win_overlay_open(win_context_t *win);
bool win_prepare_backbuffer(win_display_slot_t *slot);
void win_overlay_close(win_context_t *win);
void win_save_panel(void *ctx, bool opening);
bool win_confirm_exit(void *ctx, snip_exit_source_t source, bool editing);
bool win_hdr_output(void *ctx, const uint8_t *png, size_t length, int32_t mode,
                    const uint32_t *bgra, int32_t width, int32_t height);
bool win_choose_color(void *ctx, uint32_t *rgb);
snip_layer_handle_t win_layer_get(void *ctx, int32_t display_index, snip_layer_kind_t kind);
void win_layer_bind_texture(void *ctx, snip_layer_handle_t layer, void *tex, int32_t w, int32_t h);
void win_layer_set_solid(void *ctx, snip_layer_handle_t layer, uint32_t premul_bgra);
void win_layer_upload_dirty(void *ctx,
                            snip_layer_handle_t layer,
                            snip_rect_t dirty_rect,
                            const uint32_t *pixels_bgra,
                            int32_t full_width,
                            int32_t full_height,
                            int32_t stride_pixels);
void win_layer_set_box(void *ctx,
                       snip_layer_handle_t layer,
                       snip_rect_t frame,
                       uint8_t opacity,
                       bool visible);
void win_layer_commit(void *ctx);

/* Native GDI text measurement and rasterization (win_text.c). */
void win_text_reset(void);
snip_size_t win_text_measure(void *ctx, const snip_font_t *font, const char *text_utf8, size_t len);
void win_text_rasterize(void *ctx,
                        const snip_font_t *font,
                        const char *text_utf8,
                        size_t len,
                        uint8_t *alpha_buf,
                        int32_t width,
                        int32_t height,
                        int32_t stride_bytes);
bool win_text_rasterize_bgra(void *ctx,
                             const snip_font_t *font,
                             const char *text_utf8,
                             size_t len,
                             uint32_t bg_rgb,
                             uint32_t fg_rgb,
                             uint8_t *buf,
                             int32_t width,
                             int32_t height,
                             int32_t stride_bytes);
void win_ime_set_caret(void *ctx, int32_t display_index, snip_rect_t caret_rect);
void win_ime_end(win_display_slot_t *slot);
void win_list_fonts(void (*add)(void *, const char *), void *user);

/* Preferences window (win_preferences.c). */
void win_settings_show(void *ctx);
bool win_prefs_active(void);

/* Clipboard, file saving, Pin windows, OCR results and scrolling capture (win_io.c). */
bool win_clipboard_write_image(void *ctx, const uint32_t *px, int32_t w, int32_t h, int32_t stride);
bool win_clipboard_write_text(void *ctx, const char *text_utf8, size_t len);
bool win_save_named(const WCHAR *path, const uint32_t *px, int w, int h, int stride,
                    const uint8_t *png, size_t size, bool replace);
bool win_image_save_file(void *ctx,
                         const char *path_utf8,
                         snip_image_format_t format,
                         const uint32_t *px,
                         int32_t w,
                         int32_t h,
                         int32_t stride);
bool win_image_save_dialog(void *ctx,
                           const char *default_name_utf8,
                           const uint32_t *px,
                           int32_t w,
                           int32_t h,
                           int32_t stride);
bool win_pin_create(void *ctx,
                    int32_t display_index,
                    snip_rect_t frame,
                    const uint32_t *px,
                    int32_t w,
                    int32_t h,
                    int32_t stride);
void win_pin_toggle_all(void *ctx);
void win_watch_pin_order(void);
void win_pin_restore_order(win_context_t *win);
void win_pin_close_all(win_context_t *win);
bool win_pin_open(win_context_t *win, const wchar_t *path, SIZE *size);
bool win_save_in(wchar_t path[MAX_PATH], const uint32_t *px, int w, int h, const uint8_t *png, size_t length);
bool win_ocr_key(MSG *msg);
void win_ocr_panel(void *ctx, int32_t display, snip_rect_t region, const char *text, size_t len);
void win_ocr_show_result(void *ctx, const char *text_utf8, size_t text_len);
bool win_ocr_recognize_async(void *ctx,
                             const uint32_t *px,
                             int32_t w,
                             int32_t h,
                             int32_t stride,
                             snip_ocr_callback_t callback,
                             void *user_data);
void win_ocr_complete(win_context_t *win);
bool win_ocr_packed(void);
bool win_ocr_installed(void);
bool win_ocr_download(BYTE *data, DWORD max, DWORD *size);
void win_ocr_manage(win_context_t *win, bool install);
void win_ocr_refresh(win_context_t *win);
void win_ocr_prepare(win_context_t *win);
void win_ocr_stop(void);
int win_ocr_child(const char *handle);
typedef void (__cdecl *win_ocr_line_t)(void *, int, int, int, int, const char *, int);
bool win_ocr_offline(const uint32_t *pixels, int width, int height, win_ocr_line_t emit, void *ctx);
bool win_long_capture_start(void *ctx, int32_t display_index, snip_rect_t region);
typedef struct {
    POINT grab;
    bool active, placed, tracking, move_cursor;
} win_bar_drag_t;

bool win_bar_drag(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, win_bar_drag_t *drag);
void win_bar_refresh_shortcuts(void);
bool win_long_active(void);
DWORD win_long_save(HWND panel, bool enable);
uint32_t win_modifiers(void);
void win_long_cancel(void);
int win_record_state(void);
void win_record_shortcuts(bool enable);
void win_record_sync_pause(bool allowed);
typedef enum { WIN_UPDATE_CHECK, WIN_UPDATE_AUTO, WIN_UPDATE_INSTALL } win_update_request_t;
void win_update_start(win_context_t *win, win_update_request_t request);
void win_tray_update(const char *tag);
void win_update_finish(win_context_t *win);
void win_update_resume(void);
void win_record_command(bool stop);
void win_record_set_border(bool visible);
void win_record_shutdown(void);
void win_record_start(void *ctx, int32_t display_index, snip_rect_t region, bool as_gif);
const WCHAR *win_config_name(void);
void win_apply_preferences(void);
void win_refresh_appearance(void);
void win_tray_restore(void);
WCHAR *win_process_name(DWORD pid, WCHAR path[MAX_PATH]);
bool win_use_config_directory(const WCHAR *dir);
size_t win_config_path(void *ctx, char *out_path, size_t out_cap);

#endif /* SNIP_WIN_PLATFORM_H */

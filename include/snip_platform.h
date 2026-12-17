/*
 * snip_platform.h
 *
 * Zero-copy C ABI contract implemented by each OS platform backend.
 */

#ifndef SNIP_PLATFORM_H
#define SNIP_PLATFORM_H

#include "snip_types.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Async callback delivering candidate window or element snap rectangles. */
typedef void (*snip_snap_callback_t)(int32_t display_index,
                                     const snip_rect_t *rects,
                                     int32_t rect_count,
                                     void *user_data);

/* Async callback delivering recognized OCR UTF-8 text. */
typedef void (*snip_ocr_callback_t)(const char *text_utf8,
                                    size_t text_len,
                                    bool ok,
                                    void *user_data);

typedef enum {
    SNIP_EXIT_ESC,
    SNIP_EXIT_RIGHT,
    SNIP_EXIT_CLOSE
} snip_exit_source_t;

/* Virtual table of OS-specific services consumed by the shared Zig core. */
typedef struct {
    void *context;

    /* Return monotonic clock timestamp in milliseconds. */
    double (*now_ms)(void *context);

    /* Capture all active displays and prepare per-display overlay windows. */
    bool (*capture_begin)(void *context, snip_display_list_t *out_displays);

    /* Ensure CPU-readable BGRA pixels are mapped for the given display. */
    bool (*capture_map_cpu)(void *context, int32_t display_index, snip_display_t *display);

    /* Close overlay windows and release captured frame resources. */
    void (*capture_end)(void *context);

    /* Query window and UI element rectangles under a point asynchronously. */
    void (*snap_query_async)(void *context,
                             int32_t display_index,
                             snip_point_t point,
                             snip_snap_callback_t callback,
                             void *user_data);

    /* Create or fetch a retained compositor layer on the specified display. */
    snip_layer_handle_t (*layer_get)(void *context,
                                     int32_t display_index,
                                     snip_layer_kind_t kind);

    /* Bind a captured GPU surface directly to a layer without CPU copy. */
    void (*layer_bind_texture)(void *context,
                               snip_layer_handle_t layer,
                               void *native_texture,
                               int32_t width,
                               int32_t height);

    /* Fill a layer with a solid premultiplied BGRA color (stretched 1x1). */
    void (*layer_set_solid)(void *context,
                            snip_layer_handle_t layer,
                            uint32_t premul_bgra);

    /* Upload only the dirty rectangle of premultiplied BGRA pixels to a layer. */
    void (*layer_upload_dirty)(void *context,
                               snip_layer_handle_t layer,
                               snip_rect_t dirty_rect,
                               const uint32_t *pixels_bgra,
                               int32_t full_width,
                               int32_t full_height,
                               int32_t stride_pixels);

    /* Update a layer's screen box, opacity, and visibility without re-upload. */
    void (*layer_set_box)(void *context,
                          snip_layer_handle_t layer,
                          snip_rect_t frame,
                          uint8_t opacity,
                          bool visible);

    /* Atomically commit all pending compositor layer updates for this frame. */
    void (*layer_commit)(void *context);

    /* Measure UTF-8 text dimensions using the OS native font engine. */
    snip_size_t (*text_measure)(void *context,
                                const snip_font_t *font,
                                const char *text_utf8,
                                size_t text_len);

    /* Rasterize UTF-8 text into an 8-bit alpha mask buffer. */
    void (*text_rasterize)(void *context,
                           const snip_font_t *font,
                           const char *text_utf8,
                           size_t text_len,
                           uint8_t *alpha_buf,
                           int32_t width,
                           int32_t height,
                           int32_t stride_bytes);

    /* ClearType (subpixel-antialiased) text rasterization into a BGRA buffer. */
    bool (*text_rasterize_bgra)(void *context,
                                const snip_font_t *font,
                                const char *text_utf8,
                                size_t text_len,
                                uint32_t bg_rgb,
                                uint32_t fg_rgb,
                                uint8_t *buf,
                                int32_t width,
                                int32_t height,
                                int32_t stride_bytes);

    /* Inform the OS input method of the active text annotation caret box. */
    void (*ime_set_caret)(void *context,
                          int32_t display_index,
                          snip_rect_t caret_rect);

    /* Write a premultiplied or opaque BGRA image to the system clipboard. */
    bool (*clipboard_write_image)(void *context,
                                  const uint32_t *pixels_bgra,
                                  int32_t width,
                                  int32_t height,
                                  int32_t stride_pixels);

    /* Write UTF-8 text (such as a picked hex color or OCR result) to clipboard. */
    bool (*clipboard_write_text)(void *context,
                                 const char *text_utf8,
                                 size_t text_len);

    /* Encode a BGRA image to disk using the OS native image codec. */
    bool (*image_save_file)(void *context,
                            const char *path_utf8,
                            snip_image_format_t format,
                            const uint32_t *pixels_bgra,
                            int32_t width,
                            int32_t height,
                            int32_t stride_pixels);

    /* The native save panel appends the configured extension to the supplied stem.
     * An empty stem requests the user's timestamped naming rule. */
    bool (*image_save_dialog)(void *context,
                              const char *default_name_utf8,
                              const uint32_t *pixels_bgra,
                              int32_t width,
                              int32_t height,
                              int32_t stride_pixels);

    /* Create an always-on-top floating pin window showing the captured image. */
    bool (*pin_create)(void *context,
                       int32_t display_index,
                       snip_rect_t frame,
                       const uint32_t *pixels_bgra,
                       int32_t width,
                       int32_t height,
                       int32_t stride_pixels);

    /* Toggle visibility of all active pin windows. */
    void (*pin_toggle_all)(void *context);

    /* Run local OCR on a cropped BGRA region in an isolated worker/helper. */
    bool (*ocr_recognize_async)(void *context,
                                const uint32_t *pixels_bgra,
                                int32_t width,
                                int32_t height,
                                int32_t stride_pixels,
                                snip_ocr_callback_t callback,
                                void *user_data);

    /* Native views can request a snapshot with snip_core_get_pref_schema. */
    void (*settings_show)(void *context);

    /* Return the per-user configuration file path into out_path. */
    size_t (*config_path)(void *context, char *out_path, size_t out_cap);
    /* A missing file is an empty document. Return malloc-owned UTF-8 or NULL on error. */
    char *(*config_read)(const char *path, size_t *size);
    bool (*config_replace)(const char *path, const char *utf8, size_t size);

    /* Request clean termination of the platform event loop. */
    void (*request_quit)(void *context);

    /* Display recognized OCR text in a native selectable floating result panel. */
    void (*ocr_show_result)(void *context, const char *text_utf8, size_t text_len);
    /* Borrow text during the call. Null dismisses the selection's panel. */
    void (*ocr_panel)(void *context, int32_t display, snip_rect_t region, const char *text, size_t len);

    /* Begin an interactive scrolling long-screenshot capture over the given rect. */
    bool (*long_capture_start)(void *context, int32_t display_index, snip_rect_t region);

    /* Begin an interactive screen recording (MP4 or GIF) over the given rect. */
    void (*record_start)(void *context, int32_t display_index, snip_rect_t region, bool as_gif);

    /* Modal capture controls leave the session intact when dismissed. */
    bool (*choose_color)(void *context, uint32_t *rgb);
    /* Synchronous enumeration. Family names are borrowed for one callback. */
    void (*list_fonts)(void (*add)(void *, const char *), void *user);
    bool (*confirm_exit)(void *context, snip_exit_source_t source, bool editing);
    /* HDR PNG output, 0 automatic, 1 save panel, 2 clipboard with SDR fallback,
       3 SDR source notification, 4 encoding error. Buffers are borrowed. */
    bool (*hdr_output)(void *context, const uint8_t *png, size_t length, int32_t mode,
                       const uint32_t *bgra, int32_t width, int32_t height);
    /* Read up to 25 by 19 tightly packed pixels. Only the live picker samples
       the desktop. All other tiles must come from the same frozen frame. */
    bool (*picker_sample)(void *context, int32_t display, snip_rect_t rect, uint32_t *pixels);
    /* Restart one hover timer on the UI thread. A zero delay cancels it. */
    void (*tooltip_timer)(void *context, uint32_t delay_ms);
    /* Hide a frozen overlay for Save As. Restore it only if saving failed or was cancelled. */
    void (*save_panel)(void *context, bool opening);
    /* Arrow keys during selection move the real pointer in capture pixels. */
    void (*nudge_cursor)(void *context, int32_t display, int32_t dx, int32_t dy);
    /* Zero only when another recording can start. Includes the ready bar. */
    int (*record_state)(void);
    /* Absolute offset from the opening position, in display pixels. */
    bool (*pin_move_editor)(void *context, int32_t dx, int32_t dy);
    /* Optional opaque BGRA copy from a frozen display. Write only the
       requested rectangle to tightly packed rows, never sample live pixels. */
    bool (*capture_read)(void *context, int32_t display, snip_rect_t rect, uint32_t *pixels);
} snip_platform_t;

#ifdef __cplusplus
}
#endif

#endif /* SNIP_PLATFORM_H */

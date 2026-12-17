/*
 * win_text.c
 *
 * Native GDI font measurement and grayscale glyph alpha extraction on Windows.
 */

#include "win_platform.h"
#include <imm.h>
#include <stdlib.h>
#include <string.h>

int win_wide(const char *text, wchar_t *dst, int capacity) {
    return MultiByteToWideChar(CP_UTF8, 0, text, -1, dst, capacity);
}

int win_utf8(const wchar_t *text, char *dst, int capacity) {
    return WideCharToMultiByte(CP_UTF8, 0, text, -1, dst, capacity, NULL, NULL);
}

const wchar_t *win_label(win_label_t dst, unsigned label_id) {
    const char *text = snip_core_win_label(snip_core_language(), label_id);
    if (!win_wide(text, dst, 160)) dst[0] = 0;
    return dst;
}

BOOL win_append_menu(HMENU menu, UINT flags, UINT_PTR id, unsigned label_id) {
    win_label_t text;
    return AppendMenuW(menu, flags, id, win_label(text, label_id));
}

/* GDI silently substitutes a different family when a requested face is
 * absent. Check each CJK family only on first use, never per glyph. */
static int CALLBACK found_face(const LOGFONTW *font, const TEXTMETRICW *metrics, DWORD type, LPARAM result) {
    (void)font; (void)metrics; (void)type;
    *(bool *)result = true;
    return 0;
}

static const wchar_t latin_ui[] = L"Segoe UI";

static const wchar_t *ui_face(uint32_t lang) {
    static const wchar_t *const families[][2] = {
        {L"Microsoft YaHei UI", L"Microsoft YaHei"},
        {L"Microsoft JhengHei UI", L"Microsoft JhengHei"},
        {L"Yu Gothic UI", L"Meiryo UI"},
        {L"Malgun Gothic", L"Noto Sans KR"}
    };
    static const wchar_t *faces[ARRAYSIZE(families)];
    unsigned i = lang - 2;
    if (i >= ARRAYSIZE(families)) return latin_ui;
    if (faces[i]) return faces[i];
    HDC dc = CreateCompatibleDC(NULL);
    if (!dc) return families[i][0];
    const wchar_t *names[] = {families[i][0], families[i][1], L"Noto Sans SC", families[0][0], families[1][0], L"SimHei"};
    faces[i] = latin_ui;
    for (unsigned j = 0; j < ARRAYSIZE(names); ++j) {
        LOGFONTW spec = {.lfCharSet = DEFAULT_CHARSET};
        lstrcpynW(spec.lfFaceName, names[j], LF_FACESIZE);
        bool found = false;
        EnumFontFamiliesExW(dc, &spec, found_face, (LPARAM)&found, 0);
        if (found) {
            faces[i] = names[j];
            break;
        }
    }
    DeleteDC(dc);
    return faces[i];
}

const wchar_t *win_ui_face(void) {
    return ui_face(snip_core_language());
}

/* Paths, clipboard text and annotations can use another script even when
 * the interface is in English. Keep measurement and painting in sync. */
static uint32_t text_language(const wchar_t *text, size_t count) {
    uint32_t lang = snip_core_language();
    for (size_t i = 0; i < count; i++) {
        unsigned c = text[i];
        if (c < 0x3000) continue;
        if (c >= 0x3040 && c <= 0x30ff) return 4;
        if (c >= 0xac00 && c <= 0xd7af) return 5;
        if (c <= 0x9fff && (lang < 2 || lang > 5)) lang = 2;
    }
    return lang;
}

const wchar_t *win_text_face(const wchar_t *text, size_t count) {
    return ui_face(text_language(text, count));
}

HFONT win_content_font(const WCHAR *face, UINT dpi) {
    return CreateFontW(-MulDiv(14, dpi, 96), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
                       OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, FF_SWISS, face);
}

typedef struct {
    void (*add)(void *, const char *);
    void *user;
} font_list_t;

static int CALLBACK add_face(const LOGFONTW *font, const TEXTMETRICW *metrics, DWORD type, LPARAM data) {
    (void)metrics;
    const wchar_t *name = font->lfFaceName;
    if (!*name || *name == L'@' || (type & RASTER_FONTTYPE)) return 1;
    const font_list_t *list = (const font_list_t *)data;
    char family[LF_FACESIZE * 4];
    if (win_utf8(name, family, sizeof(family))) list->add(list->user, family);
    return 1;
}

void win_list_fonts(void (*add)(void *, const char *), void *user) {
    HDC dc = GetDC(NULL);
    if (!dc) return;
    font_list_t list = { add, user };
    LOGFONTW filter = { .lfCharSet = DEFAULT_CHARSET };
    EnumFontFamiliesExW(dc, &filter, add_face, (LPARAM)&list, 0);
    ReleaseDC(NULL, dc);
}

/* Rasterize at the requested pixel size so GDI grid-fits stems. Supersampling
 * small text by 3x and averaging it back down removed the hinting and left the
 * preferences looking soft next to the native ClearType controls of 1.x. */
static int samples(const snip_font_t *font) {
    (void)font;
    return 1;
}

static HFONT create_win_font(const snip_font_t *font, const wchar_t *face, bool cleartype) {
    return CreateFontW(
        -(int)(font->pixel_size * samples(font) + 0.5f),
        0,
        0,
        0,
        font->bold && samples(font) == 1 ? FW_BOLD : FW_NORMAL,
        font->italic,
        FALSE,
        FALSE,
        DEFAULT_CHARSET,
        OUT_DEFAULT_PRECIS,
        CLIP_DEFAULT_PRECIS,
        cleartype ? CLEARTYPE_QUALITY : ANTIALIASED_QUALITY,
        DEFAULT_PITCH | FF_SWISS,
        face);
}

/* All text rendering runs on the UI thread. Keep the magnifier's small set of
 * fonts and one reusable grayscale scratch surface until the capture closes. */
static struct {
    HDC dc;
    const wchar_t *faces[8];
    wchar_t names[8][LF_FACESIZE];
    HFONT fonts[8];
    snip_font_t keys[8];
    bool cleartype[8];
    size_t next;
    HBITMAP dib;
    uint32_t *pixels;
    int32_t width, height;
} cache;

void win_text_reset(void) {
    if (cache.dc) DeleteDC(cache.dc);
    if (cache.dib) DeleteObject(cache.dib);
    for (size_t i = 0; i < ARRAYSIZE(cache.fonts); i++) {
        if (cache.fonts[i]) DeleteObject(cache.fonts[i]);
    }
    memset(&cache, 0, sizeof(cache));
}

/* Select a cached face for both measurement and rasterization. */
static HDC select_font(const snip_font_t *font, const wchar_t *face, bool cleartype) {
    bool custom = font->family && *font->family;
    if (!cache.dc) {
        cache.dc = CreateCompatibleDC(NULL);
        if (!cache.dc) return NULL;
        SetBkMode(cache.dc, TRANSPARENT);
        SetTextColor(cache.dc, RGB(255, 255, 255));
    }
    for (size_t i = 0; i < ARRAYSIZE(cache.fonts); i++) {
        const snip_font_t *key = &cache.keys[i];
        if (cache.fonts[i] && cache.cleartype[i] == cleartype && key->pixel_size == font->pixel_size &&
            key->bold == font->bold && key->italic == font->italic &&
            (cache.faces[i] == face || (custom && !lstrcmpW(cache.faces[i], face)))) {
            SelectObject(cache.dc, cache.fonts[i]);
            return cache.dc;
        }
    }
    HFONT hfont = create_win_font(font, face, cleartype);
    if (!hfont) return NULL;
    size_t index = cache.next++ % ARRAYSIZE(cache.fonts);
    SelectObject(cache.dc, hfont);
    if (cache.fonts[index]) DeleteObject(cache.fonts[index]);
    cache.faces[index] = custom ? lstrcpynW(cache.names[index], face, LF_FACESIZE) : face;
    cache.keys[index] = *font;
    cache.cleartype[index] = cleartype;
    cache.fonts[index] = hfont;
    return cache.dc;
}

/* Some Han forms, e.g. the Chinese language name, are absent from the
 * Japanese and Korean UI fonts. Avoid GDI font linking for these labels. */
static HDC text_run(const snip_font_t *font, const wchar_t *wide, int remaining, int *length, bool cleartype) {
    int units = min(remaining, 8192);
    if (units < remaining && IS_HIGH_SURROGATE(wide[units - 1])) --units;
    *length = units;
    wchar_t custom[LF_FACESIZE];
    const wchar_t *face = custom;
    uint32_t lang = 0;
    if (!font->family || !*font->family || !win_wide(font->family, custom, LF_FACESIZE)) {
        lang = text_language(wide, units);
        face = ui_face(lang);
        if (font->monospace && face == latin_ui) face = L"Consolas";
    }
    HDC dc = select_font(font, face, cleartype);
    if (dc && (lang == 4 || lang == 5 || face == custom)) {
        for (int i = 0; i < units; i++) {
            if (wide[i] < 0x3400 || wide[i] > 0x9fff) continue;
            WORD glyphs[64];
            int n = min(units - i, (int)ARRAYSIZE(glyphs));
            if (GetGlyphIndicesW(dc, wide + i, n, glyphs, GGI_MARK_NONEXISTING_GLYPHS) != (DWORD)n) break;
            for (int j = 0; j < n; j++) {
                if (glyphs[j] != 0xffff || wide[i + j] < 0x3400 || wide[i + j] > 0x9fff) continue;
                // A missing Han glyph must not replace the selected font
                // for Latin text on either side of the same line.
                if (face == custom) {
                    if (i + j) {
                        *length = i + j;
                        return dc;
                    }
                    int end = 1;
                    while (end < units && wide[end] >= 0x3400 && wide[end] <= 0x9fff) ++end;
                    *length = end;
                }
                return select_font(font, ui_face(2), cleartype);
            }
            i += n - 1;
        }
    }
    return dc;
}

/* Keep short labels on the stack without imposing a 255-character annotation limit. */
static wchar_t *wide_text(const char *utf8, size_t len, wchar_t local[256], int *units) {
    if (!utf8 || !len || len > INT_MAX) return NULL;
    wchar_t *buf = len <= 256 ? local : (wchar_t *)malloc(len * sizeof(wchar_t));
    if (!buf) return NULL;
    *units = MultiByteToWideChar(CP_UTF8, 0, utf8, (int)len, buf, (int)len);
    if (*units) return buf;
    if (buf != local) free(buf);
    return NULL;
}

/* Measure UTF-8 text pixel dimensions using GDI. */
snip_size_t win_text_measure(void *ctx, const snip_font_t *font, const char *text_utf8, size_t len) {
    (void)ctx;
    snip_size_t out = { 0, 0 };

    wchar_t local[256];
    int units;
    wchar_t *wide = wide_text(text_utf8, len, local, &units);
    if (!wide) return out;
    int k = samples(font);
    SIZE sz = { 0, 0 };
    for (int at = 0, n; at < units; at += n) {
        HDC dc = text_run(font, wide + at, units - at, &n, false);
        SIZE span;
        if (!dc || !GetTextExtentPoint32W(dc, wide + at, n, &span)) goto done;
        sz.cx += span.cx;
        sz.cy = max(sz.cy, span.cy);
    }
    out.width = (sz.cx + k - 1) / k + 2 + (font->italic ? (int32_t)(font->pixel_size * 0.2f + 0.5f) : 0);
    out.height = (sz.cy + k - 1) / k + 2;
done:
    if (wide != local) free(wide);
    return out;
}

/* Hinted native-size text has thin antialiased edges, which read lighter than
 * the old supersampled glyphs. Push partial coverage toward full ink while
 * leaving solid pixels and the foreground colour untouched. */
static uint8_t boost_coverage(int coverage) {
    if (coverage <= 0) return 0;
    if (coverage >= 255) return 255;
    return (uint8_t)(coverage + (coverage * (255 - coverage) + 255) / 510);
}

static uint8_t boost_channel(int value, int bg, int fg) {
    int span = fg - bg;
    if (!span) return (uint8_t)value;
    int delta = value - bg;
    int coverage = (delta * 255) / span;
    if (coverage <= 0 || coverage >= 255) return (uint8_t)value;
    int boosted = boost_coverage(coverage);
    int mixed = bg + (span * boosted) / 255;
    if (mixed < 0) mixed = 0;
    if (mixed > 255) mixed = 255;
    return (uint8_t)mixed;
}

/* Rasterize white antialiased GDI text on black into an 8-bit alpha mask. */
void win_text_rasterize(void *ctx,
                        const snip_font_t *font,
                        const char *text_utf8,
                        size_t len,
                        uint8_t *alpha_buf,
                        int32_t width,
                        int32_t height,
                        int32_t stride_bytes) {
    (void)ctx;
    if (!alpha_buf || width <= 0 || height <= 0 || stride_bytes < width) return;
    int k = samples(font);
    if (width > INT_MAX / k || height > INT_MAX / k) return;
    wchar_t local[256];
    int units;
    wchar_t *wide = wide_text(text_utf8, len, local, &units);
    if (!wide) return;
    int n;
    HDC dc = text_run(font, wide, units, &n, false);
    if (!dc) goto done;
    int w = width * k, h = height * k;
    if (cache.width < w || cache.height < h) {
        int new_w = max(w, cache.width), new_h = max(h, cache.height);
        uint32_t *bits;
        HBITMAP dib = win_bitmap(new_w, new_h, &bits);
        if (!dib) goto done;
        if (!SelectObject(dc, dib)) {
            DeleteObject(dib);
            goto done;
        }
        if (cache.dib) DeleteObject(cache.dib);
        cache.dib = dib;
        cache.width = new_w;
        cache.height = new_h;
        cache.pixels = bits;
    }

    RECT clip = { 0, 0, w, h };
    SetBkColor(dc, k == 1 ? RGB(128, 128, 128) : RGB(0, 0, 0));
    SetTextColor(dc, RGB(255, 255, 255));
    /* GDI accepts at most 8192 UTF-16 units per call. Never read the
     * previous line out of the shared bitmap after a failed draw. */
    for (int at = 0, x = k;;) {
        if (!ExtTextOutW(dc, x, k, ETO_CLIPPED | (at ? 0 : ETO_OPAQUE), &clip, wide + at, n, NULL)) goto done;
        if (at + n == units) break;
        SIZE span;
        if (!GetTextExtentPoint32W(dc, wide + at, n, &span)) goto done;
        x += span.cx;
        if (x >= w) break;
        at += n;
        if (!text_run(font, wide + at, units - at, &n, k == 1)) goto done;
    }
    GdiFlush();

    for (int32_t y = 0; y < height; y++) {
        uint8_t *dst = alpha_buf + (size_t)y * (size_t)stride_bytes;
        const uint32_t *src = cache.pixels + (size_t)y * k * cache.width;
        if (k == 1) {
            /* Text over arbitrary image content cannot pre-fill the real
             * background. Rendering ClearType against mid-gray and deriving
             * luminance coverage keeps subpixel-shaped edges (sharper stems
             * than plain grayscale AA) while staying a plain alpha mask. */
            for (int32_t x = 0; x < width; x++) {
                const uint32_t px = src[x];
                int lum = ((px & 0xff) + ((px >> 8) & 0xff) + ((px >> 16) & 0xff)) / 3;
                int coverage = (lum - 128) * 255 / 127;
                if (coverage < 0) coverage = 0;
                if (coverage > 255) coverage = 255;
                dst[x] = boost_coverage(coverage);
            }
            continue;
        }
        for (int32_t x = 0; x < width; ++x, src += 3) {
            unsigned coverage = 0;
            for (int row = 0; row < 3; ++row) {
                const uint32_t *p = src + (size_t)row * cache.width;
                for (int col = 0; col < 3; ++col) {
                    unsigned a = (uint8_t)p[col];
                    if (font->bold && (x || col)) a = max(a, (uint8_t)p[col - 1]);
                    coverage += a;
                }
            }
            dst[x] = (uint8_t)((coverage + 4) / 9);
        }
    }
done:
    if (wide != local) free(wide);
}

/* Rasterize ClearType (subpixel-antialiased) text into a BGRA buffer.
 * The background color must match the surface the text is composited onto. */
bool win_text_rasterize_bgra(void *ctx,
                            const snip_font_t *font,
                            const char *text_utf8,
                            size_t len,
                            uint32_t bg_rgb,
                            uint32_t fg_rgb,
                            uint8_t *buf,
                            int32_t width,
                            int32_t height,
                            int32_t stride_bytes) {
    (void)ctx;
    if (!buf || width <= 0 || height <= 0 || (size_t)stride_bytes < (size_t)width * 4) return false;
    wchar_t local[256];
    int units;
    wchar_t *wide = wide_text(text_utf8, len, local, &units);
    if (!wide) return false;
    int n;
    HDC dc = text_run(font, wide, units, &n, true);
    if (!dc) goto done;
    int w = width, h = height;
    if (cache.width < w || cache.height < h) {
        int new_w = max(w, cache.width), new_h = max(h, cache.height);
        uint32_t *bits;
        HBITMAP dib = win_bitmap(new_w, new_h, &bits);
        if (!dib) goto done;
        if (!SelectObject(dc, dib)) {
            DeleteObject(dib);
            goto done;
        }
        if (cache.dib) DeleteObject(cache.dib);
        cache.dib = dib;
        cache.width = new_w;
        cache.height = new_h;
        cache.pixels = bits;
    }
    for (int y = 0; y < h; y++) {
        uint32_t *row = cache.pixels + (size_t)y * cache.width;
        for (int x = 0; x < w; x++) row[x] = 0xFF000000 | bg_rgb;
    }
    RECT clip = { 0, 0, w, h };
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB((fg_rgb >> 16) & 0xff, (fg_rgb >> 8) & 0xff, fg_rgb & 0xff));
    for (int at = 0, x = 0;;) {
        if (!ExtTextOutW(dc, x, 0, ETO_CLIPPED, &clip, wide + at, n, NULL)) goto done;
        if (at + n == units) break;
        SIZE span;
        if (!GetTextExtentPoint32W(dc, wide + at, n, &span)) goto done;
        x += span.cx;
        if (x >= w) break;
        at += n;
        if (!text_run(font, wide + at, units - at, &n, true)) goto done;
    }
    GdiFlush();
    int bg_b = bg_rgb & 0xff, bg_g = (bg_rgb >> 8) & 0xff, bg_r = (bg_rgb >> 16) & 0xff;
    int fg_b = fg_rgb & 0xff, fg_g = (fg_rgb >> 8) & 0xff, fg_r = (fg_rgb >> 16) & 0xff;
    for (int y = 0; y < height; y++) {
        const uint32_t *src = cache.pixels + (size_t)y * cache.width;
        uint8_t *dst = buf + (size_t)y * stride_bytes;
        for (int x = 0; x < width; x++) {
            const uint32_t px = src[x];
            dst[x * 4 + 0] = boost_channel(px & 0xff, bg_b, fg_b);
            dst[x * 4 + 1] = boost_channel((px >> 8) & 0xff, bg_g, fg_g);
            dst[x * 4 + 2] = boost_channel((px >> 16) & 0xff, bg_r, fg_r);
            dst[x * 4 + 3] = (uint8_t)(px >> 24);
        }
    }
    return true;
done:
    if (wide != local) free(wide);
    return false;
}

void win_ime_end(win_display_slot_t *slot) {
    slot->high_surrogate = 0;
    if (!slot->text_input) return;
    slot->text_input = slot->composing = false;
    ImmAssociateContext(slot->overlay_hwnd, NULL);
}

/* Keep Win32 IME composition and candidate windows next to the text annotation. */
void win_ime_set_caret(void *ctx, int32_t display_index, snip_rect_t caret_rect) {
    win_context_t *win = (win_context_t *)ctx;
    if (!win || display_index < 0 || display_index >= win->display_count) return;
    win_display_slot_t *slot = &win->slots[display_index];
    HWND hwnd = slot->overlay_hwnd;
    if (!hwnd) return;
    if (caret_rect.bottom <= caret_rect.top) {
        win_ime_end(slot);
        return;
    }
    if (!slot->text_input) {
        slot->text_input = true;
        ImmAssociateContextEx(hwnd, NULL, IACE_DEFAULT);
    }
    HIMC imc = ImmGetContext(hwnd);
    if (!imc) return;
    COMPOSITIONFORM composition = { .dwStyle = CFS_POINT, .ptCurrentPos = { caret_rect.left, caret_rect.top } };
    CANDIDATEFORM candidate = { .dwStyle = CFS_EXCLUDE,
                                .ptCurrentPos = { caret_rect.left, caret_rect.bottom },
                                .rcArea = { caret_rect.left, caret_rect.top, caret_rect.right, caret_rect.bottom } };
    ImmSetCompositionWindow(imc, &composition);
    ImmSetCandidateWindow(imc, &candidate);
    ImmReleaseContext(hwnd, imc);
}

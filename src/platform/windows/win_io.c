/*
 * win_io.c
 *
 * Clipboard CF_DIB, on-demand WIC PNG/JPEG + BMP export, floating Pin windows,
 * OCR result panel and scrolling Long Screenshot UI.
 */

#define COBJMACROS
#include "win_platform.h"
#include "win_labels.h"
#include <assert.h>
#include <commdlg.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wincodec.h>
#include <uxtheme.h>

/* Local COM GUID copies so we avoid static uuid/windowscodecs linkage bloat. */
static const GUID kClsidWicFactory = {
    0xcacaf262, 0x9370, 0x4615, { 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a }
};
static const GUID kIidWicFactory = {
    0xec5ec8a9, 0xc395, 0x4314, { 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 }
};
static const GUID kFmtPng = {
    0x1b7cfaf4, 0x713f, 0x473c, { 0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf }
};
static const GUID kFmtJpeg = {
    0x19e4a5aa, 0x5662, 0x4fc5, { 0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57 }
};
static const GUID kPix32Bgra = {
    0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f }
};
static const GUID kPix24Bgr = {
    0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c }
};

/* Build the compatibility bitmap before taking ownership of the clipboard. */
static HGLOBAL clipboard_dib(const uint32_t *px, int32_t w, int32_t h, int32_t stride) {
    if (!px || w <= 0 || h <= 0 || stride < w || (UINT)w > UINT32_MAX / 4 / (UINT)h) return NULL;

    size_t row_bytes = (size_t)w * 4;
    size_t dib_size = sizeof(BITMAPINFOHEADER) + row_bytes * (size_t)h;
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, dib_size);
    if (mem == NULL) return NULL;

    uint8_t *dst = (uint8_t *)GlobalLock(mem);
    if (dst == NULL) {
        GlobalFree(mem);
        return NULL;
    }

    BITMAPINFOHEADER *hdr = (BITMAPINFOHEADER *)dst;
    memset(hdr, 0, sizeof(*hdr));
    hdr->biSize = sizeof(BITMAPINFOHEADER);
    hdr->biWidth = w;
    hdr->biHeight = h;
    hdr->biPlanes = 1;
    hdr->biBitCount = 32;
    hdr->biCompression = BI_RGB;
    hdr->biSizeImage = (DWORD)(row_bytes * (size_t)h);

    /* Store bottom-up rows for maximum compatibility across Windows apps. */
    uint8_t *out_rows = dst + sizeof(BITMAPINFOHEADER);
    for (int32_t y = 0; y < h; y++) {
        memcpy(out_rows + (size_t)(h - 1 - y) * row_bytes,
               px + (size_t)y * (size_t)stride,
               row_bytes);
    }
    GlobalUnlock(mem);
    return mem;
}

/* Publish PNG first for HDR-aware apps, with CF_DIB for older paste targets. */
static bool publish_image(win_context_t *win, HGLOBAL dib, const uint8_t *png, size_t size) {
    if (!dib) return false;
    HGLOBAL native = NULL;
    UINT format = 0;
    if (png) {
        format = RegisterClipboardFormatW(L"PNG");
        native = GlobalAlloc(GMEM_MOVEABLE, size);
        void *dst = native ? GlobalLock(native) : NULL;
        if (!dst) {
            if (native) GlobalFree(native);
            GlobalFree(dib);
            return false;
        }
        memcpy(dst, png, size);
        GlobalUnlock(native);
    }
    if ((!png || format) && OpenClipboard(win ? win->daemon_hwnd : GetActiveWindow())) {
        if (EmptyClipboard()) {
            if (native && SetClipboardData(format, native)) native = NULL;
            if (SetClipboardData(CF_DIB, dib)) dib = NULL;
        }
        CloseClipboard();
    }
    if (native) GlobalFree(native);
    if (dib) GlobalFree(dib);
    return !native && !dib;
}

/* Write a top-down BGRA image onto the Windows clipboard as CF_DIB. */
bool win_clipboard_write_image(void *ctx, const uint32_t *px, int32_t w, int32_t h, int32_t stride) {
    bool ok = publish_image(ctx, clipboard_dib(px, w, h, stride), NULL, 0);
    if (!ok && snip_core_is_capturing()) {
        win_label_t text;
        win_notice(win_label(text, WL_COPY_FAILED), 1400);
    }
    return ok;
}

/* One transient window for action feedback. Never take focus or consume
 * a click, even while a capture or a recording is active. */
static HWND notice;
static POINT ocr_anchor;
static bool notice_blocks_strip;
static bool place_long_notice(POINT *at, RECT work, int w, int h, int gap);
static HFONT notice_font, detail_font;
static WCHAR notice_detail[512];
static RECT notice_title, notice_body;
static UINT notice_trim;
static DWORD notice_start, notice_stay;
enum { NOTICE_IN = 112, NOTICE_OUT = 192, NOTICE_ALPHA = 235 };

/* Animate the compositor's constant alpha. Keep the text rasterized once
 * and sleep through the hold, including an open-ended OCR progress notice. */
static void notice_tick(HWND hwnd) {
    DWORD age = GetTickCount() - notice_start;
    UINT alpha = NOTICE_ALPHA, delay = 16;
    if (age < NOTICE_IN) {
        UINT left = NOTICE_IN - age;
        alpha -= left * left * NOTICE_ALPHA / (NOTICE_IN * NOTICE_IN);
    } else if (!notice_stay || age < notice_stay) {
        delay = notice_stay ? notice_stay - age : 0;
        if (!delay) KillTimer(hwnd, 1);
    } else {
        UINT fading = age - notice_stay;
        if (fading >= NOTICE_OUT) {
            DestroyWindow(hwnd);
            return;
        }
        alpha -= fading * NOTICE_ALPHA / NOTICE_OUT;
    }
    if (!SetLayeredWindowAttributes(hwnd, 0, (BYTE)alpha, LWA_ALPHA) ||
        (delay && !SetTimer(hwnd, 1, delay, NULL))) DestroyWindow(hwnd);
}

static LRESULT CALLBACK notice_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_TIMER && wp == 1) {
        notice_tick(hwnd);
        return 0;
    }
    if (msg == WM_CLOSE) {
        DestroyWindow(hwnd);
        return 0;
    }
    if (msg == WM_DESTROY) {
        DeleteObject(notice_font);
        DeleteObject(detail_font);
        notice_font = detail_font = NULL;
        SecureZeroMemory(notice_detail, sizeof(notice_detail));
        notice = NULL;
    }
    if (msg == WM_PAINT) {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(hwnd, &ps);
        RECT r;
        GetClientRect(hwnd, &r);
        SetDCBrushColor(dc, RGB(32,32,32));
        FillRect(dc, &r, GetStockObject(DC_BRUSH));
        SelectObject(dc, notice_font);
        SetTextColor(dc, RGB(255,255,255));
        SetBkMode(dc, TRANSPARENT);
        wchar_t text[512];
        int n = GetWindowTextW(hwnd, text, ARRAYSIZE(text));
        UINT flags = DT_CENTER | DT_NOPREFIX | DT_SINGLELINE;
        DrawTextW(dc, text, n, &notice_title, flags | DT_END_ELLIPSIS);
        if (notice_detail[0]) {
            SelectObject(dc, detail_font);
            SetTextColor(dc, RGB(176,176,176));
            DrawTextW(dc, notice_detail, -1, &notice_body, flags | notice_trim);
        }
        EndPaint(hwnd, &ps);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* Drain a previous notice only when present. A normal first frame
 * must never incur a compositor round trip. */
void win_notice_clear(void) {
    if (!notice) return;
    DestroyWindow(notice);
    DwmFlush();
}

/* Keep the anchor for the single pending OCR request. A user may
 * move the pointer to another display while the worker is running. */
static POINT capture_anchor(void) {
    snip_point_t p;
    if (snip_core_selection_center(&p)) return (POINT){p.x, p.y};
    POINT at = {0};
    GetCursorPos(&at);
    return at;
}

void win_notice_anchor(void) {
    ocr_anchor = capture_anchor();
}

static HFONT notice_face(int height, int dpi, const WCHAR *text) {
    return CreateFontW(-MulDiv(height, dpi, 96), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                       OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, 0, win_text_face(text, lstrlenW(text)));
}

static void show_notice(POINT pt, const WCHAR *text, const WCHAR *detail, bool corner, UINT duration_ms) {
    if (notice) DestroyWindow(notice);
    if (!text || !*text) return;
    MONITORINFO mi = {.cbSize = sizeof(mi)};
    if (!GetMonitorInfoW(MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST), &mi)) return;
    WNDCLASSW cls = {.lpfnWndProc = notice_proc, .hInstance = GetModuleHandleW(NULL),
                     .lpszClassName = L"sniplite.notice"};
    RegisterClassW(&cls);
    notice = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_TRANSPARENT | WS_EX_LAYERED,
        cls.lpszClassName, text, WS_POPUP, pt.x, pt.y, 1, 1, NULL, NULL, cls.hInstance, NULL);
    if (!notice) return;
    /* WS_EX_TRANSPARENT alone only changes paint order. Layered
     * transparency also lets clicks reach other applications. */
    if (!SetLayeredWindowAttributes(notice, 0, 0, LWA_ALPHA)) {
        DestroyWindow(notice);
        return;
    }
    /* Keep recording toasts capturable: DXGI turns WDA-excluded windows
     * into opaque black rectangles on Windows 10 (issue #140). */
    int dpi = GetDpiForWindow(notice);
    int pad = MulDiv(16, dpi, 96);
    notice_font = notice_face(13, dpi, text);
    HDC dc = GetDC(notice);
    HGDIOBJ old = SelectObject(dc, notice_font);
    SIZE sz = {0}, body = {0};
    GetTextExtentPoint32W(dc, text, lstrlenW(text), &sz);
    if (detail && *detail) {
        lstrcpynW(notice_detail, detail, ARRAYSIZE(notice_detail));
        for (WCHAR *p = notice_detail; *p; ++p) if (*p < L' ') *p = L' ';
        detail_font = notice_face(11, dpi, notice_detail);
        SelectObject(dc, detail_font);
        GetTextExtentPoint32W(dc, notice_detail, lstrlenW(notice_detail), &body);
        notice_trim = corner ? DT_PATH_ELLIPSIS : DT_END_ELLIPSIS;
    }
    SelectObject(dc, old);
    ReleaseDC(notice, dc);
    RECT r = mi.rcWork;
    int limit = MulDiv(360, dpi, 96);
    int w = min(min(max(sz.cx, body.cx), limit) + 2 * pad, r.right - r.left);
    int gap = body.cy ? MulDiv(3, dpi, 96) : 0;
    int h = sz.cy + body.cy + gap + pad;
    notice_title = (RECT){pad / 2, pad / 2, w - pad / 2, h};
    notice_body = notice_title;
    notice_body.top += sz.cy + gap;
    int x = corner ? r.right - w - pad : pt.x - w / 2;
    int y = corner ? r.bottom - h - pad : pt.y - h / 2;
    SetWindowRgn(notice, CreateRoundRectRgn(0, 0, w + 1, h + 1, pad, pad), FALSE);
    POINT at = { max(r.left, min(x, r.right-w)), max(r.top, min(y, r.bottom-h)) };
    notice_blocks_strip = win_long_active() && !place_long_notice(&at, r, w, h, pad / 2) &&
                          !win_exclude_from_capture(notice);
    SetWindowPos(notice, HWND_TOPMOST, at.x, at.y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    notice_start = GetTickCount();
    notice_stay = duration_ms;
    if (!SetTimer(notice, 1, 16, NULL)) DestroyWindow(notice);
}

/* A command can return before its UI finishes fading. Progress messages
 * with no timeout are owned by the worker and must never keep it alive. */
bool win_notice_pending(void) {
    return notice && notice_stay;
}

void win_notice_at(POINT at, const WCHAR *text, UINT duration_ms) {
    show_notice(at, text, NULL, false, duration_ms);
}

void win_notice(const WCHAR *text, UINT duration_ms) {
    win_notice_at(capture_anchor(), text, duration_ms);
}

void win_ocr_notice(const WCHAR *text, UINT duration_ms) {
    win_notice_at(ocr_anchor, text, duration_ms);
}

void win_notice_recorded(const WCHAR *title, const WCHAR *path, const RECT *work, bool audio_warning) {
    show_notice((POINT){work->left, work->top}, title, path, true, audio_warning ? 6500 : 3000);
}

static void notice_saved(unsigned title, const WCHAR *path) {
    win_label_t text;
    show_notice(capture_anchor(), win_label(text, title), path, true, path ? 2000 : 4000);
}

/* Take the short preview before ownership of the movable block
 * passes to the clipboard. Do not put private text in the window title. */
static bool publish_text(HWND hwnd, HGLOBAL mem, const WCHAR *buf, const POINT *at) {
    WCHAR preview[ARRAYSIZE(notice_detail)];
    bool ready = buf != NULL;
    if (at && ready) lstrcpynW(preview, buf, ARRAYSIZE(preview));
    if (ready) GlobalUnlock(mem);
    bool ok = false;
    if (ready && OpenClipboard(hwnd)) {
        ok = EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, mem);
        CloseClipboard();
    }
    if (!ok && mem) GlobalFree(mem);
    if (at) {
        win_label_t title;
        show_notice(*at, win_label(title, ok ? WL_COPIED : WL_COPY_FAILED),
                    ok ? preview : NULL, false, ok ? 1500 : 3000);
    }
    return ok;
}

bool win_clipboard_write_text(void *ctx, const char *text_utf8, size_t len) {
    win_context_t *win = (win_context_t *)ctx;
    if (text_utf8 == NULL || len == 0) return false;

    int wlen = MultiByteToWideChar(CP_UTF8, 0, text_utf8, (int)len, NULL, 0);
    if (wlen <= 0) return false;

    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, (size_t)(wlen + 1) * sizeof(wchar_t));
    if (mem == NULL) return false;
    wchar_t *buf = (wchar_t *)GlobalLock(mem);
    if (buf == NULL) {
        GlobalFree(mem);
        return false;
    }
    MultiByteToWideChar(CP_UTF8, 0, text_utf8, (int)len, buf, wlen);
    buf[wlen] = L'\0';
    return publish_text(win ? win->daemon_hwnd : GetActiveWindow(), mem, buf,
                        win && win->ocr_delivering ? &ocr_anchor : NULL);
}

/* Encode BGRA pixels to PNG or JPEG via lazily loaded Windows Imaging Component. */
static bool save_via_wic(const wchar_t *wpath,
                         const GUID *container_fmt,
                         const uint32_t *px,
                         int32_t w,
                         int32_t h,
                         int32_t stride) {
    HRESULT hr_co = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    IWICImagingFactory *factory = NULL;
    IWICStream *stream = NULL;
    IWICBitmapEncoder *encoder = NULL;
    IWICBitmapFrameEncode *frame = NULL;
    bool ok = false;

    if (SUCCEEDED(CoCreateInstance(&kClsidWicFactory, NULL, CLSCTX_INPROC_SERVER, &kIidWicFactory, (void **)&factory)) &&
        factory != NULL) {
        if (SUCCEEDED(IWICImagingFactory_CreateStream(factory, &stream)) &&
            SUCCEEDED(IWICStream_InitializeFromFilename(stream, wpath, GENERIC_WRITE)) &&
            SUCCEEDED(IWICImagingFactory_CreateEncoder(factory, container_fmt, NULL, &encoder)) &&
            SUCCEEDED(IWICBitmapEncoder_Initialize(encoder, (IStream *)stream, WICBitmapEncoderNoCache)) &&
            SUCCEEDED(IWICBitmapEncoder_CreateNewFrame(encoder, &frame, NULL)) &&
            SUCCEEDED(IWICBitmapFrameEncode_Initialize(frame, NULL)) &&
            SUCCEEDED(IWICBitmapFrameEncode_SetSize(frame, (UINT)w, (UINT)h))) {
            WICPixelFormatGUID pix_fmt = kPix32Bgra;
            if (SUCCEEDED(IWICBitmapFrameEncode_SetPixelFormat(frame, &pix_fmt))) {
                HRESULT write = E_FAIL;
                if (IsEqualGUID(&pix_fmt, &kPix32Bgra)) {
                    UINT step = (UINT)stride * 4;
                    write = IWICBitmapFrameEncode_WritePixels(frame, (UINT)h, step, step * (UINT)h, (BYTE *)px);
                } else if (IsEqualGUID(&pix_fmt, &kPix24Bgr)) {
                    /* JPEG negotiates 24bpp BGR. Convert one row at a time. */
                    BYTE *row = malloc((size_t)w * 3);
                    if (row) {
                        for (int y = 0; y < h; y++) {
                            snip_core_bgra_to_bgr24(row, px + (size_t)y * stride, w);
                            write = IWICBitmapFrameEncode_WritePixels(frame, 1, (UINT)w * 3, (UINT)w * 3, row);
                            if (FAILED(write)) break;
                        }
                        free(row);
                    }
                }
                ok = SUCCEEDED(write) && SUCCEEDED(IWICBitmapFrameEncode_Commit(frame)) &&
                     SUCCEEDED(IWICBitmapEncoder_Commit(encoder));
            }
        }
    }

    if (frame != NULL) IWICBitmapFrameEncode_Release(frame);
    if (encoder != NULL) IWICBitmapEncoder_Release(encoder);
    if (stream != NULL) IWICStream_Release(stream);
    if (factory != NULL) IWICImagingFactory_Release(factory);
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return ok;
}

static bool write_bytes(HANDLE file, const void *data, size_t size) {
    DWORD written;
    return size <= MAXDWORD && WriteFile(file, data, (DWORD)size, &written, NULL) && written == size;
}

/* Write BGRA pixels directly as a 32bpp BMP image (zero external deps). */
static bool save_bmp_direct(const wchar_t *wpath, const uint32_t *px, int32_t w, int32_t h, int32_t stride) {
    HANDLE file = CreateFileW(wpath, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return false;

    DWORD row_bytes = (DWORD)w * 4;
    DWORD img_bytes = row_bytes * (DWORD)h;
    BITMAPFILEHEADER fh;
    memset(&fh, 0, sizeof(fh));
    fh.bfType = 0x4D42;
    fh.bfOffBits = sizeof(BITMAPFILEHEADER) + sizeof(BITMAPINFOHEADER);
    fh.bfSize = fh.bfOffBits + img_bytes;

    BITMAPINFOHEADER ih;
    memset(&ih, 0, sizeof(ih));
    ih.biSize = sizeof(BITMAPINFOHEADER);
    ih.biWidth = w;
    ih.biHeight = h;
    ih.biPlanes = 1;
    ih.biBitCount = 32;
    ih.biCompression = BI_RGB;
    ih.biSizeImage = img_bytes;

    bool ok = write_bytes(file, &fh, sizeof(fh)) && write_bytes(file, &ih, sizeof(ih));
    for (int32_t y = h - 1; ok && y >= 0; y--) {
        ok = write_bytes(file, px + (size_t)y * stride, row_bytes);
    }
    return CloseHandle(file) && ok;
}

/* Build a safe timestamped base name from the app active when capture began. */
static wchar_t g_app_prefix[72];

void win_remember_app(void) {
    g_app_prefix[0] = 0;
    snip_settings_t prefs = snip_core_settings();
    if (!prefs.app_prefix) return;
    HWND foreground = GetForegroundWindow();
    if (!foreground) return;
    wchar_t name[MAX_PATH] = {0};
    const wchar_t *start = name;
    if (prefs.app_title) {
        GetWindowTextW(foreground, name, MAX_PATH);
    } else {
        DWORD pid;
        if (!GetWindowThreadProcessId(foreground, &pid)) return;
        start = win_process_name(pid, name);
        if (!start) return;
        int n = lstrlenW(name);
        if (n > 4 && lstrcmpiW(name + n - 4, L".exe") == 0) name[n - 4] = 0;
    }
    int count = 0;
    while (*start && count < 68) {
        wchar_t ch = *start++;
        if (ch < 32 || wcschr(L"<>:\"/\\|?*", ch) || (!count && ch == L'.')) continue;
        g_app_prefix[count++] = ch;
    }
    if (count && IS_HIGH_SURROGATE(g_app_prefix[count - 1])) --count;
    if (count) g_app_prefix[count++] = L'_';
    g_app_prefix[count] = 0;
}

bool win_capture_stem(wchar_t *out) {
    SYSTEMTIME t;
    GetLocalTime(&t);
    uint16_t date[] = {t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond};
    char stem[64];
    if (!snip_core_file_stem(date, stem, sizeof(stem))) return false;
    lstrcpyW(out, g_app_prefix);
    int n = lstrlenW(out);
    return win_wide(stem, out + n, MAX_PATH - n) > 1;
}

int win_capture_folder(wchar_t *path, const char *folder) {
    int n = win_wide(folder, path, MAX_PATH - 1) - 1;
    if (n <= 0) return 0;
    if (path[n - 1] != L'\\' && path[n - 1] != L'/') path[n++] = L'\\';
    path[n] = 0;
    return n;
}

/* Windows may report access denied for a directory or read-only target. */
bool win_name_taken(const WCHAR *path, DWORD error) {
    return error == ERROR_FILE_EXISTS || error == ERROR_ALREADY_EXISTS ||
           (error == ERROR_ACCESS_DENIED && GetFileAttributesW(path) != INVALID_FILE_ATTRIBUTES);
}

/* Reserve a fresh file with CREATE_NEW so rapid captures cannot overwrite one another. */
static bool reserve_capture_name(wchar_t *path, int n, snip_image_format_t format, HANDLE *reserved) {
    wchar_t name[MAX_PATH];
    if (!win_capture_stem(name)) return false;
    const wchar_t *ext = format == SNIP_FORMAT_JPEG ? L"jpg" : format == SNIP_FORMAT_BMP ? L"bmp" : L"png";
    if (!n) n = win_capture_folder(path, snip_core_output_dir(false));
    if (!n || n + lstrlenW(name) + 12 >= MAX_PATH) return false;
    for (int i = 0; i < 1000; i++) {
        lstrcpyW(path + n, name);
        int end = lstrlenW(path);
        if (i) _snwprintf(path + end, MAX_PATH - end, L"_%d", i);
        lstrcatW(path, L".");
        lstrcatW(path, ext);
        HANDLE file = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        if (file != INVALID_HANDLE_VALUE) {
            if (reserved) *reserved = file;
            else CloseHandle(file);
            return true;
        }
        if (!win_name_taken(path, GetLastError())) break;
    }
    return false;
}

static bool encode_file(const WCHAR *path, snip_image_format_t format, const uint32_t *px,
                        int w, int h, int stride) {
    if (!px || w <= 0 || h <= 0 || stride < w || (UINT)stride > (MAXDWORD - 54) / 4 / (UINT)h) return false;
    if (format == SNIP_FORMAT_BMP) return save_bmp_direct(path, px, w, h, stride);
    return save_via_wic(path, format == SNIP_FORMAT_JPEG ? &kFmtJpeg : &kFmtPng, px, w, h, stride);
}

static bool save_png(HANDLE file, const uint8_t *png, size_t size) {
    if (file == INVALID_HANDLE_VALUE) return false;
    bool ok = size && write_bytes(file, png, size);
    return CloseHandle(file) && ok;
}

/* Commit a complete image on the same volume. Only Save As can replace an
 * existing file. A command forwarded to the running instance never can. */
bool win_save_named(const WCHAR *path, const uint32_t *px, int w, int h, int stride,
                    const uint8_t *png, size_t size, bool replace) {
    const WCHAR *ext = wcsrchr(path, L'.');
    snip_image_format_t fmt;
    if (ext && !lstrcmpiW(ext, L".png")) fmt = SNIP_FORMAT_PNG;
    else if (ext && (!lstrcmpiW(ext, L".jpg") || !lstrcmpiW(ext, L".jpeg"))) fmt = SNIP_FORMAT_JPEG;
    else if (ext && !lstrcmpiW(ext, L".bmp")) fmt = SNIP_FORMAT_BMP;
    else return false;
    if (!px && (!png || fmt != SNIP_FORMAT_PNG)) return false;

    WCHAR dir[MAX_PATH], temp[MAX_PATH], *name;
    DWORD n = GetFullPathNameW(path, MAX_PATH, dir, &name);
    if (!n || n >= MAX_PATH || !name) return false;
    *name = 0;
    if (!GetTempFileNameW(dir, L"snp", 0, temp)) return false;
    bool ok = png && fmt == SNIP_FORMAT_PNG ?
        save_png(CreateFileW(temp, GENERIC_WRITE, 0, NULL, TRUNCATE_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL), png, size) :
        encode_file(temp, fmt, px, w, h, stride);
    if (ok && MoveFileExW(temp, path, replace ? MOVEFILE_REPLACE_EXISTING : 0)) return true;
    DeleteFileW(temp);
    return false;
}

/* An explicit folder follows the same naming and collision rules as an
 * automatic save, without changing the user's preferred directory. */
bool win_save_in(wchar_t path[MAX_PATH], const uint32_t *px, int w, int h, const uint8_t *png, size_t length) {
    int n = lstrlenW(path);
    if (!n || n + 1 >= MAX_PATH) return false;
    if (path[n-1] != L'\\') lstrcatW(path, L"\\");
    if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES && SHCreateDirectoryExW(NULL, path, NULL) != ERROR_SUCCESS)
        return false;
    HANDLE file;
    if (!reserve_capture_name(path, lstrlenW(path), SNIP_FORMAT_PNG, png ? &file : NULL)) return false;
    if (png ? save_png(file, png, length) : encode_file(path, SNIP_FORMAT_PNG, px, w, h, w)) return true;
    DeleteFileW(path);
    return false;
}

/* Automatic saves already own a unique name. */
bool win_image_save_file(void *ctx, const char *path_utf8, snip_image_format_t format,
                         const uint32_t *px, int32_t w, int32_t h, int32_t stride) {
    (void)ctx;
    WCHAR path[MAX_PATH];
    if (!path_utf8) return false;
    if (*path_utf8) {
        return win_wide(path_utf8, path, MAX_PATH) &&
               win_save_named(path, px, w, h, stride, NULL, 0, true);
    }
    if (!reserve_capture_name(path, 0, format, NULL)) {
        notice_saved(WL_SAVE_FAILED, NULL);
        return false;
    }
    bool ok = encode_file(path, format, px, w, h, stride);
    if (!ok) DeleteFileW(path);
    notice_saved(ok ? WL_SAVED : WL_SAVE_FAILED, path);
    return ok;
}

static bool choose_image_path(wchar_t *path_buf, const char *default_name_utf8, bool hdr) {
    bool jpeg = !hdr && snip_core_settings().save_jpeg;
    wchar_t name[MAX_PATH];
    if (default_name_utf8 && *default_name_utf8) {
        if (!win_wide(default_name_utf8, name, MAX_PATH - 4)) return false;
    } else if (!win_capture_stem(name)) {
        lstrcpyW(name, L"sniplite");
    }
    /* The shell can prefer a recent folder to lpstrInitialDir. Pass the full name. */
    int n = 0;
    const char *folders[] = {snip_core_last_dir(), snip_core_output_dir(false)};
    for (int i = 0; i < 2; i++) {
        n = win_capture_folder(path_buf, folders[i]);
        if (n && n + lstrlenW(name) + 4 < MAX_PATH && GetFileAttributesW(path_buf) != INVALID_FILE_ATTRIBUTES) break;
        n = 0;
    }
    lstrcpyW(path_buf + n, name);
    lstrcatW(path_buf, jpeg ? L".jpg" : L".png");

    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = GetActiveWindow();
    ofn.lpstrFilter = hdr ? L"HDR PNG (*.png)\0*.png\0" :
        L"PNG (*.png)\0*.png\0JPEG (*.jpg)\0*.jpg;*.jpeg\0BMP (*.bmp)\0*.bmp\0";
    ofn.nFilterIndex = jpeg ? 2 : 1;
    ofn.lpstrDefExt = jpeg ? L"jpg" : L"png";
    ofn.lpstrFile = path_buf;
    ofn.nMaxFile = MAX_PATH;
    ofn.Flags = OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR;
    return GetSaveFileNameW(&ofn) != FALSE;
}

/* Only successful manual saves affect the next Save As dialog. */
static void remember_directory(void *ctx, wchar_t *path) {
    win_context_t *win = ctx;
    if (win && win->capture_path) lstrcpyW(win->capture_path, path);
    WCHAR *end = wcsrchr(path, L'\\');
    if (!end) return;
    if (end == path + 2 && path[1] == L':') end++;
    *end = 0;
    char dir[MAX_PATH * 3];
    if (win_utf8(path, dir, sizeof(dir))) snip_core_set_last_dir(dir);
}

/* Show native Win32 save dialog supporting PNG, JPEG, and BMP export. */
bool win_image_save_dialog(void *ctx,
                           const char *default_name_utf8,
                           const uint32_t *px,
                           int32_t w,
                           int32_t h,
                           int32_t stride) {
    WCHAR path[MAX_PATH];
    if (!choose_image_path(path, default_name_utf8, false)) return false;
    bool ok = win_save_named(path, px, w, h, stride, NULL, 0, true);
    if (ok) remember_directory(ctx, path);
    else notice_saved(WL_SAVE_FAILED, NULL);
    return ok;
}

bool win_hdr_output(void *ctx, const uint8_t *png, size_t length, int32_t mode,
                    const uint32_t *bgra, int32_t width, int32_t height) {
    static bool warned;
    win_label_t text;
    unsigned message;
    if (mode == 3) {
        if (warned) return true;
        warned = true;
        message = WL_NO_HDR_FRAME_WAS_AVAILABLE_THIS_IMAGE_WILL_BE_EXPORTED_IN_SDR;
    } else if (mode == 4) {
        message = WL_COULD_NOT_ENCODE_THE_HDR_IMAGE;
    } else if (!png || !length) {
        return false;
    } else if (mode == 2) {
        if (publish_image(ctx, clipboard_dib(bgra, width, height, width), png, length)) return true;
        message = WL_COULD_NOT_COPY_THE_HDR_IMAGE;
    } else {
        wchar_t path[MAX_PATH];
        HANDLE file = NULL;
        bool ready;
        if (mode == 1) {
            ready = choose_image_path(path, "", true);
            if (!ready && !CommDlgExtendedError()) return false;
        } else if (mode == 0) {
            ready = reserve_capture_name(path, 0, SNIP_FORMAT_PNG, &file);
        } else {
            return false;
        }
        bool ok = ready && (file ? save_png(file, png, length) :
                                   win_save_named(path, NULL, 0, 0, 0, png, length, true));
        if (ok) {
            if (mode == 1) remember_directory(ctx, path);
            else notice_saved(WL_SAVED, path);
            return true;
        }
        if (file) DeleteFileW(path);
        message = WL_COULD_NOT_SAVE_THE_HDR_IMAGE;
    }
    MessageBoxW(GetActiveWindow(), win_label(text, message), L"sniplite",
                MB_OK | MB_TOPMOST | (mode == 3 ? MB_ICONINFORMATION : MB_ICONERROR));
    return mode == 3;
}

/* A pin owns the unscaled image. Windows holds the last submitted layer.
 * Share a single scratch DIB across all pins on the UI thread. */
typedef struct {
    HBITMAP dib;
    uint32_t *pixels;
    int w, h;
} pin_bitmap_t;

typedef struct {
    win_context_t *win;
    HWND hwnd;
    pin_bitmap_t image;
    RECT bounds, view;
    float zoom, start_zoom, initial_fit;
    int opacity, wheel[2], corner;
    bool topmost, dragging, coarse, saving;
    POINT start, anchor;
    POINT wheel_anchor;
    RECT wheel_base;
    wchar_t badge[32];
} win_pin_data_t;

static pin_bitmap_t pin_stage;
static HWND stage_owner, editing_pin;
static snip_rect_t editing_frame;
static POINT edit_shift;
static HMONITOR stitch_monitor;
static float stitch_scale;
static const uint32_t *stitch_pixels;
static snip_size_t stitch_size;
enum { PIN_BADGE = 1, PIN_REFINE };
enum { PIN_COPY = 1, PIN_SAVE, PIN_EDIT, PIN_OCR, PIN_RESET, PIN_TOP_ALL, PIN_TOP,
       PIN_CLOSE, PIN_CLOSE_ALL, PIN_PREFS, PIN_BORDERLESS, PIN_TRANSFORM = 20 };

static win_pin_data_t *pin_data(HWND hwnd) {
    return (win_pin_data_t *)(intptr_t)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
}

static bool pin_bitmap(pin_bitmap_t *out, int w, int h) {
    out->w = w;
    out->h = h;
    out->dib = win_bitmap(w, h, &out->pixels);
    return out->dib != NULL;
}

static void release_stage(void) {
    if (pin_stage.dib) DeleteObject(pin_stage.dib);
    pin_stage = (pin_bitmap_t){0};
    stage_owner = NULL;
}

/* Large zooms stage only the visible intersection, never a 16000 x 16000 surface. */
static RECT pin_view(RECT r) {
    int w = r.right - r.left, h = r.bottom - r.top;
    int sw = GetSystemMetrics(SM_CXVIRTUALSCREEN), sh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (w <= sw && h <= sh && (int64_t)w * h < 1024 * 1024) return r;
    int x = GetSystemMetrics(SM_XVIRTUALSCREEN), y = GetSystemMetrics(SM_YVIRTUALSCREEN);
    RECT screen = {x, y, x + sw, y + sh}, view;
    if (IntersectRect(&view, &r, &screen)) return view;
    return (RECT){r.left, r.top, r.left + 1, r.top + 1};
}

static bool draw_pin_image(win_pin_data_t *p, HDC dst, RECT r, bool coarse) {
    int w = r.right - r.left, h = r.bottom - r.top;
    HDC src = CreateCompatibleDC(NULL);
    if (!src) return false;
    SelectObject(src, p->image.dib);
    BOOL ok;
    if (w == p->image.w && h == p->image.h) {
        ok = BitBlt(dst, r.left, r.top, w, h, src, 0, 0, SRCCOPY);
    } else {
        SetStretchBltMode(dst, coarse || w >= p->image.w ? COLORONCOLOR : HALFTONE);
        SetBrushOrgEx(dst, r.left, r.top, NULL);
        ok = StretchBlt(dst, r.left, r.top, w, h, src, 0, 0, p->image.w, p->image.h, SRCCOPY);
    }
    DeleteDC(src);
    return ok != FALSE;
}

static bool draw_pin(win_pin_data_t *p, HDC dst, RECT r, bool coarse) {
    if (!draw_pin_image(p, dst, r, coarse)) return false;
    HBRUSH brush = GetStockObject(DC_BRUSH);
    if (!snip_core_settings().pin_borderless) {
        SetDCBrushColor(dst, GetForegroundWindow() == p->hwnd ? RGB(26, 140, 255) : RGB(128, 128, 128));
        FrameRect(dst, &r, brush);
    }
    if (*p->badge) {
        int pad = MulDiv(6, GetDpiForWindow(p->hwnd), 96);
        HFONT font = CreateFontW(-2 * pad, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
                                0, 0, CLEARTYPE_QUALITY, DEFAULT_PITCH, win_ui_face());
        HDC src = CreateCompatibleDC(dst);
        if (src) {
            HGDIOBJ old = SelectObject(src, font);
            SIZE sz = {0};
            GetTextExtentPoint32W(src, p->badge, lstrlenW(p->badge), &sz);
            int tw = sz.cx + 2 * pad, th = sz.cy + pad;
            RECT label = {max(0, r.left), max(0, r.top), 0, 0};
            label.right = min(r.right, label.left + tw);
            label.bottom = min(r.bottom, label.top + th);
            BITMAPINFO bi = {0};
            bi.bmiHeader = (BITMAPINFOHEADER){sizeof(BITMAPINFOHEADER), tw, -th, 1, 32, BI_RGB, 0, 0, 0, 0, 0};
            uint32_t *pixels = NULL;
            HBITMAP dib = CreateDIBSection(NULL, &bi, DIB_RGB_COLORS, (void **)&pixels, NULL, 0);
            if (dib && pixels) {
                SelectObject(src, dib);
                // ClearType fringes against unknown backgrounds on layered
                // windows; pre-fill the known badge background like the
                // recording popup (0015) and the preferences text path.
                PatBlt(src, 0, 0, tw, th, WHITENESS);
                SetBkMode(src, OPAQUE);
                SetBkColor(src, RGB(32, 32, 32));
                SetTextColor(src, RGB(255, 255, 255));
                DrawTextW(src, p->badge, -1, &(RECT){0, 0, tw, th},
                          DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
                GdiFlush();
                SetDIBitsToDevice(dst, label.left, label.top, tw, th, 0, 0, 0, th,
                                  pixels, &bi, DIB_RGB_COLORS);
            }
            if (dib) DeleteObject(dib);
            SelectObject(src, old);
            DeleteDC(src);
        }
        if (font) DeleteObject(font);
    }
    return true;
}

/* A drag, turn or visibility correction moves the zoom origin. Repainting
 * a badge or changing opacity leaves it alone. */
static void pin_geometry(win_pin_data_t *p, RECT bounds, RECT view) {
    if (!EqualRect(&p->bounds, &bounds)) p->wheel_base = (RECT){0};
    p->bounds = bounds;
    p->view = view;
}

/* Commit geometry and pixels in one operation so a resize cannot leave an old outline. */
static bool present_pin(win_pin_data_t *p, RECT bounds, bool coarse) {
    RECT view = pin_view(bounds);
    SIZE size = {view.right - view.left, view.bottom - view.top};
    if (!pin_stage.dib || pin_stage.w < size.cx || pin_stage.h < size.cy) {
        release_stage();
        if (!pin_bitmap(&pin_stage, (size.cx + 63) & ~63, (size.cy + 63) & ~63)) return false;
    }
    bool large = (int64_t)pin_stage.w * pin_stage.h >= 1024 * 1024;
    bool timer = (large || coarse) && SetTimer(p->hwnd, PIN_REFINE, 120, NULL);
    if (!timer) coarse = false;
    if (large) stage_owner = p->hwnd;
    RECT image = bounds;
    OffsetRect(&image, -view.left, -view.top);
    HDC dc = CreateCompatibleDC(NULL);
    if (!dc) return false;
    SelectObject(dc, pin_stage.dib);
    IntersectClipRect(dc, 0, 0, size.cx, size.cy);
    bool drawn = draw_pin(p, dc, image, coarse);
    POINT position = {view.left, view.top}, origin = {0};
    BLENDFUNCTION blend = {AC_SRC_OVER, 0, (BYTE)(p->opacity * 255 / 100), 0};
    BOOL ok = drawn && UpdateLayeredWindow(p->hwnd, NULL, &position, &size, dc, &origin, 0, &blend, ULW_ALPHA);
    DeleteDC(dc);
    if (large && !timer) release_stage();
    if (ok) {
        pin_geometry(p, bounds, view);
        p->coarse = coarse;
    }
    return ok != FALSE;
}

/* A turn or a reset can move a partially visible pin entirely off-screen. */
static void keep_pin_visible(RECT *bounds) {
    HMONITOR monitor = MonitorFromRect(bounds, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi = { .cbSize = sizeof(mi) };
    if (!GetMonitorInfoW(monitor, &mi)) return;
    RECT r = mi.rcWork;
    int w = min(24, bounds->right - bounds->left);
    int h = min(24, bounds->bottom - bounds->top);
    int dx = max(r.left + w - bounds->right, min(0, r.right - w - bounds->left));
    int dy = max(r.top + h - bounds->bottom, min(0, r.bottom - h - bounds->top));
    OffsetRect(bounds, dx, dy);
}

static void move_pin(win_pin_data_t *p, int x, int y, bool final) {
    RECT bounds = p->bounds, shifted = p->view;
    OffsetRect(&bounds, x - bounds.left, y - bounds.top);
    if (final) keep_pin_visible(&bounds);
    if (EqualRect(&bounds, &p->bounds)) return;
    OffsetRect(&shifted, bounds.left - p->bounds.left, bounds.top - p->bounds.top);
    RECT view = pin_view(bounds);
    if (!EqualRect(&view, &shifted)) {
        present_pin(p, bounds, p->coarse);
    } else if (SetWindowPos(p->hwnd, NULL, view.left, view.top, 0, 0, SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOSIZE)) {
        pin_geometry(p, bounds, view);
    }
}

static void pin_status(win_pin_data_t *p, const wchar_t *text) {
    lstrcpynW(p->badge, text, ARRAYSIZE(p->badge));
    SetTimer(p->hwnd, PIN_BADGE, 900, NULL);
    present_pin(p, p->bounds, p->coarse);
}

static void zoom_pin(win_pin_data_t *p, float z, POINT anchor, int steps) {
    bool wheel = steps && !p->dragging;
    z = snip_core_pin_zoom(z, steps, max(p->image.w, p->image.h), p->initial_fit);
    /* Project from the first wheel tick. Feeding rounded pixels back into
     * MulDiv makes an equal number of ticks in reverse drift by several pixels. */
    RECT old = wheel && !IsRectEmpty(&p->wheel_base) && anchor.x == p->wheel_anchor.x &&
               anchor.y == p->wheel_anchor.y ? p->wheel_base : p->bounds;
    int w = max(8, (int)(p->image.w * z + 0.5f)), h = max(8, (int)(p->image.h * z + 0.5f));
    int x = anchor.x - MulDiv(anchor.x - old.left, w, old.right - old.left);
    int y = anchor.y - MulDiv(anchor.y - old.top, h, old.bottom - old.top);
    wsprintfW(p->badge, L"%d%%", (int)(z * 100 + 0.5f));
    SetTimer(p->hwnd, PIN_BADGE, 900, NULL);
    RECT bounds = {x, y, x + w, y + h};
    if (z == 1 || p->dragging) keep_pin_visible(&bounds);
    if (!present_pin(p, bounds, w < p->image.w)) return;
    p->zoom = z;
    if (wheel && x == bounds.left && y == bounds.top) {
        p->wheel_anchor = anchor;
        p->wheel_base = old;
    } else p->wheel_base = (RECT){0};
}

static void pin_top(win_pin_data_t *p, bool top) {
    p->topmost = top;
    SetWindowPos(p->hwnd, top ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
}

void win_pin_set_top(win_context_t *win, bool top) {
    for (int i = 0; i < win->pin_count; ++i) {
        win_pin_data_t *p = pin_data(win->pin_windows[i]);
        if (p && p->topmost != top) pin_top(p, top);
    }
}

/* Explorer can raise a taskbar after the fullscreen overlay closes.
 * Only restore a visible pin if the taskbar actually covers it. */
static void restore_above_taskbar(win_context_t *win, HWND bar) {
    RECT r;
    if (!bar || !IsWindowVisible(bar) || !GetWindowRect(bar, &r)) return;
    for (int i = win->pin_count - 1; i >= 0; --i) {
        HWND hwnd = win->pin_windows[i];
        win_pin_data_t *p = pin_data(hwnd);
        RECT hit;
        if (!p || !p->topmost || p->dragging || !IsWindowVisible(hwnd) ||
            !IntersectRect(&hit, &r, &p->bounds)) continue;
        POINT pt = {(hit.left + hit.right) / 2, (hit.top + hit.bottom) / 2};
        if (GetAncestor(WindowFromPoint(pt), GA_ROOT) == bar)
            SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
}

void win_pin_restore_order(win_context_t *win) {
    if (win->pins_hidden || win->display_count || !win->pin_count) return;
    restore_above_taskbar(win, FindWindowW(L"Shell_TrayWnd", NULL));
    HWND bar = NULL;
    while ((bar = FindWindowExW(NULL, bar, L"Shell_SecondaryTrayWnd", NULL)) != NULL)
        restore_above_taskbar(win, bar);
}

/* Replace only after the new surface has been accepted by Windows. */
static bool replace_pin(win_pin_data_t *p, pin_bitmap_t image) {
    pin_bitmap_t old = p->image;
    RECT bounds = p->bounds;
    if (old.w != image.w || old.h != image.h) {
        int w = bounds.bottom - bounds.top, h = bounds.right - bounds.left;
        int x = bounds.left + (h - w) / 2, y = bounds.top + (w - h) / 2;
        bounds = (RECT){x, y, x + w, y + h};
        keep_pin_visible(&bounds);
    }
    p->image = image;
    p->badge[0] = 0;
    if (!present_pin(p, bounds, false)) {
        p->image = old;
        DeleteObject(image.dib);
        return false;
    }
    DeleteObject(old.dib);
    return true;
}

static void transform_pin(win_pin_data_t *p, unsigned op) {
    bool turn = op == SNIP_PIN_CW || op == SNIP_PIN_CCW;
    int w = p->image.w, h = p->image.h;
    pin_bitmap_t next;
    if (p->saving || !pin_bitmap(&next, turn ? h : w, turn ? w : h)) return;
    if (!snip_core_pin_transform(next.pixels, p->image.pixels, w, h, op)) {
        DeleteObject(next.dib);
        return;
    }
    replace_pin(p, next);
}

/* Only the pin and controls have alpha. The desktop behind them stays live. */
bool win_pin_capture_begin(void *ctx, snip_display_list_t *list) {
    /* Only the long editor can take over a live, unsaved stitch. */
    if (win_long_active() && !stitch_pixels) return false;
    if (!editing_pin && !stitch_pixels) return win_capture_begin(ctx, list);
    win_context_t *win = ctx;
    win_pin_data_t *p = editing_pin ? pin_data(editing_pin) : NULL;
    HMONITOR monitor = p ? MonitorFromWindow(editing_pin, MONITOR_DEFAULTTONEAREST) : stitch_monitor;
    MONITORINFO info = { .cbSize = sizeof(info) };
    if ((!p && !stitch_pixels) || win->display_count || !GetMonitorInfoW(monitor, &info)) return false;
    int w = info.rcMonitor.right - info.rcMonitor.left, h = info.rcMonitor.bottom - info.rcMonitor.top;
    snip_rect_t box = editing_frame;
    if (box.left < 0 || box.top < 0 || box.right > w || box.bottom > h ||
        box.right <= box.left || box.bottom <= box.top) return false;
    pin_bitmap_t canvas, editor;
    if (!pin_bitmap(&canvas, w, h)) return false;
    memset(canvas.pixels, 0, (size_t)w * h * sizeof(uint32_t));
    HDC dc = CreateCompatibleDC(NULL);
    RECT dst = {box.left, box.top, box.right, box.bottom};
    bool ok = dc && SelectObject(dc, canvas.dib);
    if (ok && p) ok = draw_pin_image(p, dc, dst, false);
    if (ok && !p) {
        BITMAPINFO source = {0};
        source.bmiHeader = (BITMAPINFOHEADER){sizeof(BITMAPINFOHEADER), stitch_size.width, -stitch_size.height, 1, 32};
        SetStretchBltMode(dc, HALFTONE);
        SetBrushOrgEx(dc, box.left, box.top, NULL);
        int drawn = StretchDIBits(dc, box.left, box.top, box.right - box.left, box.bottom - box.top,
                                  0, 0, stitch_size.width, stitch_size.height, stitch_pixels, &source, DIB_RGB_COLORS, SRCCOPY);
        ok = drawn > 0;
    }
    ok = ok && GdiFlush();
    if (dc) DeleteDC(dc);
    if (!ok || !pin_bitmap(&editor, w, h)) {
        DeleteObject(canvas.dib);
        return false;
    }
    /* GDI may clear the alpha byte even for an opaque source. */
    for (int y = box.top; y < box.bottom; ++y)
        win_opaque(canvas.pixels + (size_t)y * w + box.left, box.right - box.left);
    if (!p) {
        list->pin_pixels = stitch_pixels;
        list->pin_size = stitch_size;
    } else if (box.right - box.left != p->image.w || box.bottom - box.top != p->image.h) {
        list->pin_pixels = p->image.pixels;
        list->pin_size = (snip_size_t){p->image.w, p->image.h};
    }
    float scale = p ? GetDpiForWindow(editing_pin) / 96.0f : stitch_scale;
    win->slots[0] = (win_display_slot_t){
        .monitor = monitor, .monitor_rect = info.rcMonitor, .scale_factor = scale,
        .pixel_width = w, .pixel_height = h, .screen_dib = canvas.dib,
        .screen_pixels = canvas.pixels, .screen_stride = w, .back_pixels = editor.pixels, .editor_dib = editor.dib
    };
    list->displays[0] = (snip_display_t){
        .bounds = {info.rcMonitor.left, info.rcMonitor.top, info.rcMonitor.right, info.rcMonitor.bottom},
        .scale_factor = scale, .pixel_width = w, .pixel_height = h, .stride_pixels = w,
        .pixels_bgra = canvas.pixels, .native_texture = canvas.pixels
    };
    list->count = win->display_count = 1;
    if (win_overlay_open(win)) return true;
    win_capture_end(win);
    return false;
}

/* Move the transparent editor, keeping its backing pixels and undo stack local. */
bool win_pin_move_editor(void *ctx, int32_t dx, int32_t dy) {
    win_context_t *win = ctx;
    win_display_slot_t *slot = win->slots;
    if (!editing_pin || !slot->overlay_hwnd) return false;
    int x = dx - edit_shift.x, y = dy - edit_shift.y;
    RECT *r = &slot->monitor_rect;
    if (!SetWindowPos(slot->overlay_hwnd, NULL, r->left + x, r->top + y, 0, 0,
                      SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE)) return false;
    OffsetRect(r, x, y);
    edit_shift = (POINT){dx, dy};
    return true;
}

void win_pin_edit_end(void) {
    HWND hwnd = editing_pin;
    editing_pin = NULL;
    stitch_pixels = NULL;
    POINT shift = edit_shift;
    edit_shift = (POINT){0};
    win_pin_data_t *p = hwnd ? pin_data(hwnd) : NULL;
    if (p) {
        if (shift.x || shift.y) move_pin(p, p->bounds.left + shift.x, p->bounds.top + shift.y, true);
        ShowWindow(hwnd, SW_SHOWNA);
        SetForegroundWindow(hwnd);
    }
}

static void edit_pin(win_pin_data_t *p) {
    if (editing_pin || p->saving || p->dragging || snip_core_is_capturing() || win_long_active()) return;
    MONITORINFO info = { .cbSize = sizeof(info) };
    if (!GetMonitorInfoW(MonitorFromWindow(p->hwnd, MONITOR_DEFAULTTONEAREST), &info)) return;
    RECT r = p->bounds;
    OffsetRect(&r, -info.rcMonitor.left, -info.rcMonitor.top);
    editing_frame = snip_core_pin_frame((snip_rect_t){r.left, r.top, r.right, r.bottom},
        info.rcMonitor.right - info.rcMonitor.left, info.rcMonitor.bottom - info.rcMonitor.top);
    editing_pin = p->hwnd;
    if (snip_core_pin_edit(editing_frame)) ShowWindow(p->hwnd, SW_HIDE);
    else win_pin_edit_end();
}

static void free_pin(win_pin_data_t *p) {
    DeleteObject(p->image.dib);
    free(p);
}

void win_pin_close_all(win_context_t *win) {
    /* WM_NCDESTROY removes entries synchronously, including nested closes. */
    while (win->pin_count) {
        int before = win->pin_count;
        if (!DestroyWindow(win->pin_windows[before - 1]) || win->pin_count >= before) break;
    }
}

static void pin_command(win_pin_data_t *p, int cmd) {
    win_label_t text;
    win_context_t *win = p->win;
    switch (cmd) {
        case PIN_COPY: {
            bool ok = win_clipboard_write_image(win, p->image.pixels, p->image.w, p->image.h, p->image.w);
            pin_status(p, win_label(text, ok ? WL_COPIED : WL_COPY_FAILED));
            break;
        }
        case PIN_SAVE: {
            /* A nested dialog may close the pin while still reading its image. */
            if (p->saving) break;
            p->saving = true;
            bool ok = win_image_save_dialog(NULL, "", p->image.pixels, p->image.w, p->image.h, p->image.w);
            p->saving = false;
            if (!p->hwnd) free_pin(p);
            else if (ok) pin_status(p, win_label(text, WL_SAVED));
            break;
        }
        case PIN_EDIT: edit_pin(p); break;
        case PIN_OCR:
            if (!snip_core_pin_ocr(p->image.pixels, p->image.w, p->image.h))
                pin_status(p, win_label(text, WL_OCR_UNAVAILABLE));
            break;
        case PIN_RESET: zoom_pin(p, 1, (POINT){p->bounds.left, p->bounds.top}, 0); break;
        case PIN_TOP_ALL:
            snip_core_pin_default(!snip_core_settings().pin_top);
            win_apply_preferences();
            if (win->prefs_hwnd) InvalidateRect(win->prefs_hwnd, NULL, FALSE);
            break;
        case PIN_TOP: pin_top(p, !p->topmost); break;
        case PIN_BORDERLESS: {
            snip_core_pin_borderless(!snip_core_settings().pin_borderless);
            for (int i = 0; i < win->pin_count; i++) {
                win_pin_data_t *q = pin_data(win->pin_windows[i]);
                if (q && q->hwnd) present_pin(q, q->bounds, true);
            }
            break;
        }
        case PIN_CLOSE: DestroyWindow(p->hwnd); break;
        case PIN_CLOSE_ALL: win_pin_close_all(win); break;
        case PIN_PREFS: snip_core_on_action(SNIP_ACTION_OPEN_SETTINGS); break;
        default:
            if (cmd > PIN_TRANSFORM && cmd <= PIN_TRANSFORM + SNIP_PIN_FLIP_Y) transform_pin(p, cmd - PIN_TRANSFORM);
            break;
    }
}

bool win_pin_hotkey(win_context_t *win, snip_hotkey_t key) {
    HWND active = GetForegroundWindow();
    for (int i = 0; i < win->pin_count; i++) {
        if (win->pin_windows[i] != active) continue;
        unsigned cmd = snip_core_pin_key(key.key, key.modifiers);
        win_pin_data_t *p = pin_data(active);
        if (!p || !cmd) return false;
        pin_command(p, cmd);
        return true;
    }
    return false;
}

static void append_pin_key(HMENU menu, UINT flags, int cmd, unsigned label_id) {
    win_label_t text;
    const wchar_t *name = win_label(text, label_id);
    char binding[32];
    wchar_t label[96];
    snip_core_pin_label(cmd, binding);
    lstrcpynW(label, name, 60);
    if (*binding) {
        int n = lstrlenW(label);
        label[n++] = L'\t';
        win_wide(binding, label + n, 32);
    }
    AppendMenuW(menu, flags, cmd, label);
}

static void pin_menu(win_pin_data_t *p, POINT point) {
    HMENU menu = CreatePopupMenu();
    if (!menu) return;
    UINT edit = MF_STRING | (p->saving || snip_core_is_capturing() || win_long_active() ? MF_GRAYED : 0);
    snip_settings_t prefs = snip_core_settings();
    append_pin_key(menu, MF_STRING, PIN_COPY, WL_COPY);
    append_pin_key(menu, MF_STRING | (p->saving ? MF_GRAYED : 0), PIN_SAVE, WL_SAVE_AS);
    win_append_menu(menu, edit, PIN_EDIT, WL_EDIT_SPACE);
    if (prefs.ocr_enabled) win_append_menu(menu, MF_STRING, PIN_OCR, WL_RECOGNIZE_AND_COPY);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    HMENU transforms = CreatePopupMenu();
    if (transforms) {
        win_append_menu(transforms, MF_STRING, PIN_TRANSFORM + SNIP_PIN_CW, WL_ROTATE_RIGHT_90);
        win_append_menu(transforms, MF_STRING, PIN_TRANSFORM + SNIP_PIN_CCW, WL_ROTATE_LEFT_90);
        win_append_menu(transforms, MF_STRING, PIN_TRANSFORM + SNIP_PIN_FLIP_X, WL_FLIP_HORIZONTALLY);
        win_append_menu(transforms, MF_STRING, PIN_TRANSFORM + SNIP_PIN_FLIP_Y, WL_FLIP_VERTICALLY);
        win_append_menu(menu, MF_POPUP | edit, (UINT_PTR)transforms, WL_ROTATE_AND_FLIP);
    }
    win_append_menu(menu, MF_STRING | (p->zoom == 1 ? MF_GRAYED : 0), PIN_RESET, WL_ORIGINAL_SIZE);
    win_append_menu(menu, MF_STRING | (prefs.pin_top ? MF_CHECKED : 0), PIN_TOP_ALL, WL_KEEP_PINS_ON_TOP_BY_DEFAULT);
    win_append_menu(menu, MF_STRING | (p->topmost ? MF_CHECKED : 0), PIN_TOP, WL_KEEP_THIS_PIN_ON_TOP);
    win_append_menu(menu, MF_STRING | (prefs.pin_borderless ? MF_CHECKED : 0), PIN_BORDERLESS, WL_NO_BORDER);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    win_append_menu(menu, MF_STRING, PIN_CLOSE, WL_CLOSE_ESC);
    win_append_menu(menu, MF_STRING, PIN_CLOSE_ALL, WL_CLOSE_ALL_PINS);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    win_append_menu(menu, MF_STRING, PIN_PREFS, WL_PREFERENCES);
    HWND hwnd = p->hwnd;
    SetForegroundWindow(hwnd);
    int cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, point.x, point.y, 0, hwnd, NULL);
    DestroyMenu(menu);
    if (pin_data(hwnd) == p) pin_command(p, cmd);
}

enum { PIN_LEFT = 1, PIN_RIGHT = 2, PIN_UP = 4, PIN_DOWN = 8 };

static int pin_corner(win_pin_data_t *p, POINT pt) {
    RECT r = p->bounds;
    int grip = MulDiv(8, GetDpiForWindow(p->hwnd), 96);
    int dx = min(grip, (r.right - r.left) / 3), dy = min(grip, (r.bottom - r.top) / 3);
    int x = pt.x < r.left + dx ? PIN_LEFT : pt.x >= r.right - dx ? PIN_RIGHT : 0;
    int y = pt.y < r.top + dy ? PIN_UP : pt.y >= r.bottom - dy ? PIN_DOWN : 0;
    return x && y ? x | y : 0;
}

static LRESULT CALLBACK pin_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    win_pin_data_t *p = pin_data(hwnd);
    if (!p) return DefWindowProcW(hwnd, msg, wp, lp);
    switch (msg) {
        case WM_ERASEBKGND: return 1;
        case WM_PAINT: ValidateRect(hwnd, NULL); return 0;
        case WM_PRINTCLIENT: {
            RECT r = p->bounds;
            OffsetRect(&r, -p->view.left, -p->view.top);
            draw_pin(p, (HDC)wp, r, p->coarse);
            return 0;
        }
        case WM_ACTIVATE: PostMessageW(hwnd, WM_APP + 1, 0, 0); break;
        case WM_APP + 1:
            if (IsWindowVisible(hwnd)) present_pin(p, p->bounds, p->coarse);
            return 0;
        case WM_DPICHANGED: return 0;
        case WM_DISPLAYCHANGE: {
            RECT r = p->bounds;
            keep_pin_visible(&r);
            present_pin(p, r, false);
            return 0;
        }
        case WM_SETCURSOR: {
            POINT pt;
            if (LOWORD(lp) != HTCLIENT || (!p->dragging && !GetCursorPos(&pt))) break;
            int corner = p->dragging ? p->corner : pin_corner(p, pt);
            bool nw = corner == (PIN_LEFT | PIN_UP) || corner == (PIN_RIGHT | PIN_DOWN);
            SetCursor(LoadCursorW(NULL, !corner ? IDC_SIZEALL : nw ? IDC_SIZENWSE : IDC_SIZENESW));
            return TRUE;
        }
        case WM_LBUTTONDOWN: {
            SetCapture(hwnd);
            p->dragging = true;
            p->start = (POINT){(short)LOWORD(lp), (short)HIWORD(lp)};
            ClientToScreen(hwnd, &p->start);
            p->corner = pin_corner(p, p->start);
            p->start_zoom = p->zoom;
            p->anchor.x = p->corner & PIN_LEFT ? p->bounds.right : p->bounds.left;
            p->anchor.y = p->corner & PIN_UP ? p->bounds.bottom : p->bounds.top;
            return 0;
        }
        case WM_MOUSEMOVE:
        case WM_LBUTTONUP:
            if (p->dragging) {
                POINT at = {(short)LOWORD(lp), (short)HIWORD(lp)};
                ClientToScreen(hwnd, &at);
                int dx = at.x - p->start.x, dy = at.y - p->start.y;
                if (p->corner) {
                    float w = (float)p->image.w, h = (float)p->image.h;
                    if (p->corner & PIN_LEFT) dx = -dx;
                    if (p->corner & PIN_UP) dy = -dy;
                    float z = p->start_zoom + (dx * w + dy * h) / (w * w + h * h);
                    if (z != p->zoom) zoom_pin(p, z, p->anchor, 0);
                } else move_pin(p, p->anchor.x + dx, p->anchor.y + dy, msg == WM_LBUTTONUP);
                if (msg == WM_LBUTTONUP) ReleaseCapture();
            }
            return 0;
        case WM_CAPTURECHANGED: p->dragging = false; return 0;
        case WM_LBUTTONDBLCLK: DestroyWindow(hwnd); return 0;
        case WM_MOUSEWHEEL: {
            int opacity = (LOWORD(wp) & MK_CONTROL) != 0;
            int delta = p->wheel[opacity] + GET_WHEEL_DELTA_WPARAM(wp);
            int steps = delta / WHEEL_DELTA;
            p->wheel[opacity] = delta % WHEEL_DELTA;
            if (!steps) return 0;
            if (opacity) {
                p->opacity = min(100, max(10, p->opacity + steps * 10));
                win_label_t format;
                wchar_t text[32];
                wsprintfW(text, win_label(format, WL_OPACITY_D), p->opacity);
                pin_status(p, text);
            } else {
                POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
                zoom_pin(p, p->zoom, pt, steps);
            }
            return 0;
        }
        case WM_CONTEXTMENU: {
            POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
            if (pt.x == -1 && pt.y == -1) pt = (POINT){p->view.left, p->view.top};
            pin_menu(p, pt);
            return 0;
        }
        case WM_SYSKEYDOWN:
        case WM_KEYDOWN: {
            uint32_t mods = win_modifiers();
            unsigned cmd = snip_core_pin_key((uint32_t)wp, mods);
            if (wp == VK_ESCAPE) DestroyWindow(hwnd);
            else if (wp == VK_SPACE && (!mods || mods == SNIP_MOD_SHIFT) && !(lp & (1u << 30))) edit_pin(p);
            else if (cmd) pin_command(p, cmd);
            else if (msg == WM_SYSKEYDOWN) break;
            return 0;
        }
        case WM_TIMER:
            if (wp == PIN_BADGE) {
                KillTimer(hwnd, PIN_BADGE);
                p->badge[0] = 0;
                present_pin(p, p->bounds, p->coarse);
            } else if (wp == PIN_REFINE) {
                if (p->coarse) present_pin(p, p->bounds, false);
                KillTimer(hwnd, PIN_REFINE);
                if (stage_owner == hwnd) release_stage();
            }
            return 0;
        case WM_NCDESTROY: {
            win_context_t *win = p->win;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            for (int i = win->pin_count - 1; i >= 0; --i) {
                if (win->pin_windows[i] == hwnd) {
                    win->pin_windows[i] = win->pin_windows[--win->pin_count];
                    break;
                }
            }
            if (!win->pin_count) {
                free(win->pin_windows);
                win->pin_windows = NULL;
                win->pin_capacity = 0;
            }
            if (!win->pin_count || stage_owner == hwnd) release_stage();
            /* The last visible pin may have been created over a hidden group. */
            win->pins_hidden = win->pin_count > 0;
            for (int i = 0; i < win->pin_count; ++i) {
                if (win->pin_windows[i] == editing_pin || IsWindowVisible(win->pin_windows[i])) {
                    win->pins_hidden = false;
                    break;
                }
            }
            if (editing_pin == hwnd) {
                editing_pin = NULL;
                snip_core_cancel_capture();
            }
            p->hwnd = NULL;
            if (!p->saving) free_pin(p);
            break;
        }
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* Takes ownership of the bitmap, including on window creation failure. */
static bool present_new_pin(win_context_t *win, int x, int y, pin_bitmap_t image, bool at_cursor) {
    static ATOM cls;
    if (!cls) {
        WNDCLASSEXW wc = { .cbSize = sizeof(wc), .style = CS_DBLCLKS, .lpfnWndProc = pin_wnd_proc,
                          .hInstance = win->instance, .hCursor = LoadCursorW(NULL, IDC_SIZEALL),
                          .lpszClassName = L"sniplite_next.pin" };
        cls = RegisterClassExW(&wc);
    }
    win_pin_data_t *p = calloc(1, sizeof(*p));
    if (!p || !cls) {
        DeleteObject(image.dib);
        free(p);
        return false;
    }
    p->win = win;
    p->image = image;
    p->zoom = 1;
    p->opacity = 100;
    p->topmost = snip_core_settings().pin_top;
    int w = image.w, h = image.h;
    if (at_cursor) {
        POINT pt = {0};
        MONITORINFO info = { .cbSize = sizeof(info) };
        GetCursorPos(&pt);
        x = pt.x - w / 2;
        y = pt.y - h / 2;
        if (GetMonitorInfoW(MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST), &info)) {
            RECT work = info.rcWork;
            float fit_x = 0.9f * (work.right - work.left) / w;
            float fit_y = 0.9f * (work.bottom - work.top) / h;
            p->zoom = min(1.0f, min(fit_x, fit_y));
            w = max(8, (int)(w * p->zoom + 0.5f));
            h = max(8, (int)(h * p->zoom + 0.5f));
            x = max(work.left, min(work.right - w, pt.x - w / 2));
            y = max(work.top, min(work.bottom - h, pt.y - h / 2));
        }
    }
    p->initial_fit = p->zoom;
    HWND hwnd = CreateWindowExW((p->topmost ? WS_EX_TOPMOST : 0) | WS_EX_TOOLWINDOW | WS_EX_LAYERED,
                               MAKEINTATOM(cls), L"sniplite", WS_POPUP, x, y, 1, 1,
                               NULL, NULL, win->instance, NULL);
    if (!hwnd) {
        free_pin(p);
        return false;
    }
    p->hwnd = hwnd;
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)p);
    if (!present_pin(p, (RECT){x, y, x + w, y + h}, false)) {
        DestroyWindow(hwnd);
        return false;
    }
    if (win->pin_count == win->pin_capacity) {
        size_t capacity = win->pin_capacity ? (size_t)win->pin_capacity * 2 : 8;
        HWND *windows = capacity <= INT32_MAX ? realloc(win->pin_windows, sizeof(*windows) * capacity) : NULL;
        if (!windows) {
            DestroyWindow(hwnd);
            return false;
        }
        win->pin_windows = windows;
        win->pin_capacity = (int32_t)capacity;
    }
    win->pin_windows[win->pin_count++] = hwnd;
    win_watch_pin_order();
    win->pins_hidden = false;
    ShowWindow(hwnd, SW_SHOWNA);
    SetForegroundWindow(hwnd);
    return true;
}

/* Start each new pin at its captured physical size regardless of monitor DPI. */
bool win_pin_create(void *ctx, int32_t display_index, snip_rect_t frame, const uint32_t *px,
                    int32_t w, int32_t h, int32_t stride) {
    win_context_t *win = ctx;
    if (!win || !px || w <= 0 || h <= 0 || stride < w) return false;
    bool replacing = editing_pin && display_index == 0;
    pin_bitmap_t image;
    if (!pin_bitmap(&image, w, h)) return false;
    for (int32_t y = 0; y < h; ++y)
        memcpy(image.pixels + (size_t)y * w, px + (size_t)y * stride, (size_t)w * sizeof(uint32_t));
    if (replacing) {
        win_pin_data_t *p = pin_data(editing_pin);
        if (p && w == p->image.w && h == p->image.h) return replace_pin(p, image);
        DeleteObject(image.dib);
        return false;
    }
    int x = frame.left, y = frame.top;
    if (display_index >= 0 && display_index < win->captured_count) {
        x += win->slots[display_index].monitor_rect.left;
        y += win->slots[display_index].monitor_rect.top;
    }
    return present_new_pin(win, x, y, image, h > frame.bottom - frame.top);
}

/* Don't keep the clipboard open during font lookup, layout or drawing. */
static WCHAR *read_pin_text(bool *large) {
    HANDLE data = GetClipboardData(CF_UNICODETEXT);
    const WCHAR *text = data ? GlobalLock(data) : NULL;
    if (!text) return NULL;
    size_t n = 0, cap = GlobalSize(data) / sizeof(WCHAR);
    if (cap > 20001) cap = 20001;
    while (n < cap && text[n]) ++n;
    *large = n > 20000;
    if (n && IS_HIGH_SURROGATE(text[n - 1])) --n;
    size_t i = 0;
    while (i < n && (text[i] == ' ' || text[i] == '\t' || text[i] == '\r' || text[i] == '\n')) ++i;
    WCHAR *copy = !*large && i < n ? malloc((n + 1) * sizeof(WCHAR)) : NULL;
    if (copy) {
        memcpy(copy, text, n * sizeof(WCHAR));
        copy[n] = 0;
    }
    GlobalUnlock(data);
    return copy;
}

/* Measure on the destination monitor. The pin zooms to fit its work area
 * without cropping the bitmap subsequently copied or saved. */
static bool pin_text_card(pin_bitmap_t *out, const WCHAR *text, bool *large) {
    POINT pt = {0};
    GetCursorPos(&pt);
    HMONITOR monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info = { .cbSize = sizeof(info) };
    GetMonitorInfoW(monitor, &info);
    UINT dpi = (UINT)(win_monitor_scale(monitor) * 96 + 0.5f);
    int pad = MulDiv(10, dpi, 96);
    RECT box = {0, 0, max(240, (info.rcWork.right - info.rcWork.left) * 3 / 5), 0};
    UINT flags = DT_NOPREFIX | DT_WORDBREAK | DT_EXPANDTABS | DT_EDITCONTROL;
    HDC dc = CreateCompatibleDC(NULL);
    HFONT font = dc ? win_content_font(win_text_face(text, lstrlenW(text)), dpi) : NULL;
    if (font) {
        SelectObject(dc, font);
        DrawTextW(dc, text, -1, &box, flags | DT_CALCRECT);
        int w = box.right + 2 * pad, h = box.bottom + 2 * pad;
        *large = w > 16000 || h > 16000 || (size_t)w * h > 32 * 1024 * 1024;
        if (!*large && box.right > 0 && box.bottom > 0 && pin_bitmap(out, w, h)) {
            SelectObject(dc, out->dib);
            PatBlt(dc, 0, 0, w, h, WHITENESS);
            SetBkMode(dc, TRANSPARENT);
            SetTextColor(dc, RGB(30,30,30));
            SetRect(&box, pad, pad, w - pad, h - pad);
            DrawTextW(dc, text, -1, &box, flags);
            GdiFlush();
        }
    }
    if (dc) DeleteDC(dc);
    if (font) DeleteObject(font);
    return out->dib != NULL;
}

/* Skip the synthesized CF_BITMAP and a second full image for ordinary BGRA
 * DIBs. Leave bitfields, palettes and less common formats to GDI. */
static bool read_pin_dib(pin_bitmap_t *out) {
    HGLOBAL data = GetClipboardData(CF_DIB);
    size_t size = data ? GlobalSize(data) : 0;
    if (size < sizeof(BITMAPINFOHEADER)) return false;
    const BITMAPINFOHEADER *b = GlobalLock(data);
    if (!b) return false;
    bool ok = false;
    if (b->biSize == sizeof(*b) && b->biBitCount == 32 && b->biCompression == BI_RGB &&
        b->biPlanes == 1 && !b->biClrUsed && b->biWidth > 0 && b->biHeight && b->biHeight != INT32_MIN) {
        int w = b->biWidth, h = abs(b->biHeight);
        if ((size_t)w <= (size - sizeof(*b)) / 4 / h && pin_bitmap(out, w, h)) {
            const uint32_t *src = (const uint32_t *)(b + 1);
            for (int y = 0; y < h; ++y) {
                int row = b->biHeight > 0 ? h - 1 - y : y;
                memcpy(out->pixels + (size_t)y * w, src + (size_t)row * w, (size_t)w * 4);
            }
            ok = true;
        }
    }
    GlobalUnlock(data);
    return ok;
}

static bool read_pin_bitmap(pin_bitmap_t *out) {
    HBITMAP bmp = GetClipboardData(CF_BITMAP);
    BITMAP bm;
    if (!bmp || !GetObjectW(bmp, sizeof(bm), &bm) || !pin_bitmap(out, bm.bmWidth, bm.bmHeight)) return false;
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = out->w;
    info.bmiHeader.biHeight = -out->h;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    HDC dc = GetDC(NULL);
    int rows = dc ? GetDIBits(dc, bmp, 0, (UINT)out->h, out->pixels, &info, DIB_RGB_COLORS) : 0;
    if (dc) ReleaseDC(NULL, dc);
    if (rows == out->h) return true;
    DeleteObject(out->dib);
    out->dib = NULL;
    return false;
}

/* Explorer can put a file on the clipboard without offering bitmap data. */
static bool read_pin_file(pin_bitmap_t *out, const wchar_t *path) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    IWICImagingFactory *factory = NULL;
    IWICBitmapDecoder *decoder = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICFormatConverter *convert = NULL;
    UINT w = 0, h = 0;
    bool ok = false;
    if (SUCCEEDED(CoCreateInstance(&kClsidWicFactory, NULL, CLSCTX_INPROC_SERVER, &kIidWicFactory, (void **)&factory)) &&
        SUCCEEDED(IWICImagingFactory_CreateDecoderFromFilename(factory, path, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder)) &&
        SUCCEEDED(IWICBitmapDecoder_GetFrame(decoder, 0, &frame)) &&
        SUCCEEDED(IWICBitmapFrameDecode_GetSize(frame, &w, &h)) && w && h && w <= 128u * 1024 * 1024 / h &&
        SUCCEEDED(IWICImagingFactory_CreateFormatConverter(factory, &convert)) &&
        SUCCEEDED(IWICFormatConverter_Initialize(convert, (IWICBitmapSource *)frame, &kPix32Bgra, WICBitmapDitherTypeNone,
                                                NULL, 0, WICBitmapPaletteTypeCustom)) && pin_bitmap(out, (int)w, (int)h)) {
        ok = SUCCEEDED(IWICFormatConverter_CopyPixels(convert, NULL, w * 4, w * h * 4, (BYTE *)out->pixels));
        if (!ok) DeleteObject(out->dib);
    }
    if (convert) IWICFormatConverter_Release(convert);
    if (frame) IWICBitmapFrameDecode_Release(frame);
    if (decoder) IWICBitmapDecoder_Release(decoder);
    if (factory) IWICImagingFactory_Release(factory);
    if (SUCCEEDED(hr)) CoUninitialize();
    return ok;
}

/* Release the clipboard before decoding a file or opening a window. */
static bool read_pin_clipboard(win_context_t *win, pin_bitmap_t *image) {
    if (!OpenClipboard(win->daemon_hwnd)) return false;
    wchar_t path[MAX_PATH] = {0};
    WCHAR *text = NULL;
    bool large = false;
    bool ok = read_pin_dib(image) || read_pin_bitmap(image);
    if (!ok) {
        HDROP drop = GetClipboardData(CF_HDROP);
        if (drop && DragQueryFileW(drop, 0, NULL, 0) < MAX_PATH) DragQueryFileW(drop, 0, path, MAX_PATH);
        if (!*path && snip_core_settings().pin_text) text = read_pin_text(&large);
    }
    CloseClipboard();
    if (text) {
        ok = pin_text_card(image, text, &large);
        free(text);
    }
    if (large) {
        win_label_t msg;
        win_notice(win_label(msg, WL_TEXT_TOO_LONG_TO_PIN), 2200);
    }
    return ok || (*path && read_pin_file(image, path));
}

/* Clipboard history: every copy (image or text, from any program) is
 * recorded; the pin hotkey walks it newest-first, ten entries max. */
#define CLIP_HISTORY_MAX 10
typedef struct {
    bool used, text;
    pin_bitmap_t image;
    wchar_t *text_data;
} clip_entry_t;
static clip_entry_t clip_hist[CLIP_HISTORY_MAX];
static int clip_hist_count = 0;
static int clip_hist_pin = 0;
static DWORD clip_hist_seq = 0;

static void clip_release(clip_entry_t *e) {
    if (e->text) {
        free(e->text_data);
    } else if (e->image.dib) {
        DeleteObject(e->image.dib);
        free(e->image.pixels);
    }
    *e = (clip_entry_t){0};
}

static void clip_store(const clip_entry_t *e) {
    if (clip_hist_count == CLIP_HISTORY_MAX) {
        clip_release(&clip_hist[0]);
        memmove(clip_hist, clip_hist + 1, (CLIP_HISTORY_MAX - 1) * sizeof(clip_entry_t));
        clip_hist_count--;
    }
    clip_hist[clip_hist_count++] = *e;
}

void win_clip_record(void) {
    if (GetClipboardSequenceNumber() == clip_hist_seq) return;
    clip_hist_seq = GetClipboardSequenceNumber();
    if (!OpenClipboard(NULL)) return;
    clip_entry_t entry = {0};
    if (read_pin_dib(&entry.image)) {
        entry.used = true;
        clip_store(&entry);
    } else {
        bool large = false;
        WCHAR *text = read_pin_text(&large);
        if (text) {
            entry.used = true;
            entry.text = true;
            entry.text_data = text;
            clip_store(&entry);
        }
    }
    CloseClipboard();
}

bool win_pin_open(win_context_t *win, const wchar_t *path, SIZE *size) {
    if (!win) return false;
    if (path && *path) {
        pin_bitmap_t image = {0};
        if (!read_pin_file(&image, path)) return false;
        win_opaque(image.pixels, (size_t)image.w * image.h);
        if (size) *size = (SIZE){ image.w, image.h };
        return present_new_pin(win, 0, 0, image, true);
    }
    win_clip_record();
    if (clip_hist_pin < clip_hist_count) {
        const clip_entry_t *e = &clip_hist[clip_hist_count - 1 - clip_hist_pin];
        clip_hist_pin++;
        if (e->text) {
            pin_bitmap_t img = {0};
            bool large = false;
            if (pin_text_card(&img, e->text_data, &large)) {
                win_opaque(img.pixels, (size_t)img.w * img.h);
                if (size) *size = (SIZE){ img.w, img.h };
                return present_new_pin(win, 0, 0, img, true);
            }
            if (large) {
                win_label_t msg;
                win_notice(win_label(msg, WL_TEXT_TOO_LONG_TO_PIN), 2200);
            }
            return false;
        }
        if (size) *size = (SIZE){ e->image.w, e->image.h };
        return present_new_pin(win, 0, 0, e->image, true);
    }
    pin_bitmap_t image = {0};
    if (!read_pin_clipboard(win, &image)) return false;
    win_opaque(image.pixels, (size_t)image.w * image.h);
    if (size) *size = (SIZE){ image.w, image.h };
    return present_new_pin(win, 0, 0, image, true);
}

/* Toggle visibility of all floating pin windows. */
void win_pin_toggle_all(void *ctx) {
    win_context_t *win = (win_context_t *)ctx;
    win->pins_hidden = win->pin_count && !win->pins_hidden;
    for (int32_t i = 0; i < win->pin_count; i++) {
        if (win->pin_windows[i] != NULL) {
            ShowWindow(win->pin_windows[i], win->pins_hidden ? SW_HIDE : SW_SHOWNA);
        }
    }
}

/* A capture owns one non-activating panel. Pin and scroll results instead get
 * independent windows and never dismiss a newer capture. */
enum { OCR_EDIT = 1000, OCR_COPY, OCR_TABLE, OCR_MD };

typedef struct {
    HWND hwnd, owner, edit;
    HFONT font;
    const WCHAR *face;
    UINT dpi;
    bool dark, table, markdown;
    POINT anchor;
    wchar_t *draft[3];
    size_t len;
    char text[];
} ocr_view_t;

static unsigned ocr_windows;
static HWND capture_ocr;

bool win_ocr_visible(void) {
    return ocr_windows != 0;
}

static ATOM ocr_class;

static int ocr_px(const ocr_view_t *v, int n) {
    return MulDiv(n, v->dpi, 96);
}

static void ocr_close(ocr_view_t *v, bool copied) {
    bool attached = v->hwnd == capture_ocr;
    HWND owner = v->owner;
    DestroyWindow(v->hwnd);
    if (!attached) return;
    if (copied) snip_core_ocr_copied();
    else {
        if (IsWindowVisible(owner)) SetForegroundWindow(owner);
        snip_core_ocr_dismiss();
    }
}

/* Copy the current editable text, including corrections made after recognition.
 * A busy clipboard leaves the text in place for another attempt. */
static void ocr_copy(ocr_view_t *v) {
    int n = GetWindowTextLengthW(v->edit);
    if (n <= 0) return;
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, ((size_t)n + 1) * sizeof(wchar_t));
    wchar_t *text = mem ? GlobalLock(mem) : NULL;
    if (text && !GetWindowTextW(v->edit, text, n + 1)) {
        GlobalUnlock(mem);
        text = NULL;
    }
    if (publish_text(v->hwnd, mem, text, &v->anchor)) ocr_close(v, true);
    else MessageBeep(MB_ICONWARNING);
}

/* Set tab stops at actual cell widths, in the dialog units used by EDIT. */
static int ocr_tabs(ocr_view_t *v, const wchar_t *text) {
    int widths[64] = {0}, columns = 0, col = 0;
    SIZE alphabet = {0};
    HDC dc = GetDC(v->hwnd);
    HGDIOBJ old = SelectObject(dc, v->font);
    GetTextExtentPoint32W(dc, L"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", 52, &alphabet);
    for (const wchar_t *s = text; *s;) {
        const wchar_t *end = s + wcscspn(s, L"\t\r\n");
        if (col < 64 && end > s) {
            SIZE size = {0};
            GetTextExtentPoint32W(dc, s, (int)(end - s), &size);
            widths[col] = max(widths[col], min(size.cx, 32000));
            columns = max(columns, col + 1);
        }
        if (!*end) break;
        col = *end == '\t' ? col + 1 : 0;
        s = end + 1;
    }
    SelectObject(dc, old);
    ReleaseDC(v->hwnd, dc);
    int unit = max(1, (alphabet.cx / 26 + 1) / 2), x = 0;
    for (int i = 0; i < columns; ++i) {
        x += widths[i] + ocr_px(v, 16);
        widths[i] = (x * 4 + unit - 1) / unit;
    }
    SendMessageW(v->edit, EM_SETTABSTOPS, columns, (LPARAM)widths);
    return x;
}

static void ocr_layout(ocr_view_t *v) {
    RECT r;
    GetClientRect(v->hwnd, &r);
    int gap = ocr_px(v, 8), bar = ocr_px(v, 44), bh = ocr_px(v, 26);
    int x = r.right, y = r.bottom - (bar + bh) / 2;
    int w = max(1, min(ocr_px(v, 84), (r.right - 5 * gap) / 4));
    const int width[] = { w, min(ocr_px(v, 72), w), min(ocr_px(v, 104), w + gap) };
    const int ids[] = { OCR_COPY, OCR_TABLE, OCR_MD };
    for (size_t i = 0; i < ARRAYSIZE(ids); i++) {
        HWND button = GetDlgItem(v->hwnd, ids[i]);
        if (!button) continue;
        x -= gap + width[i];
        MoveWindow(button, x, y, width[i], bh, TRUE);
    }
    if (v->edit) MoveWindow(v->edit, gap, gap, max(1, r.right - gap - 1), max(1, r.bottom - bar - gap), TRUE);
}

static void ocr_font(ocr_view_t *v, UINT dpi) {
    HFONT font = win_content_font(v->face ? v->face : win_ui_face(), dpi);
    v->dpi = dpi;
    if (!font) return;
    if (v->edit) SendMessageW(v->edit, WM_SETFONT, (WPARAM)font, FALSE);
    if (v->font) DeleteObject(v->font);
    v->font = font;
}

/* Convert the core's LF to CRLF once for Win32. */
static wchar_t *ocr_text(ocr_view_t *v, bool table, bool markdown) {
    const char *src = v->text;
    char *md = NULL;
    size_t len = v->len;
    if (markdown) {
        size_t capacity = len * 6 + 128;
        md = malloc(capacity);
        if (md) len = snip_core_ocr_to_markdown(src, len, md, capacity);
        if (!md || !len) {
            free(md);
            return NULL;
        }
        src = md;
    }
    wchar_t *text = malloc((len * 2 + 1) * sizeof(wchar_t));
    int count = text ? MultiByteToWideChar(CP_UTF8, 0, src, (int)len, text, (int)len) : 0;
    free(md);
    if (!text || (!count && len)) {
        free(text);
        return NULL;
    }
    if (!v->face) {
        v->face = win_text_face(text, count);
        ocr_font(v, v->dpi);
    }
    int n = count;
    for (int i = 0; i < count; ++i)
        if (text[i] == L'\n' && (!i || text[i - 1] != L'\r')) ++n;
    text[n] = 0;
    while (count) {
        wchar_t ch = text[--count];
        text[--n] = ch == L'\t' && !table ? L' ' : ch;
        if (ch == L'\n' && (!count || text[count - 1] != L'\r')) text[--n] = L'\r';
    }
    return text;
}

/* Switching formats must not discard corrections. Only edited, inactive
 * modes need a draft. Keep the current control intact on allocation failure. */
static int ocr_edit(ocr_view_t *v, bool table, bool markdown) {
    if (v->edit && SendMessageW(v->edit, EM_GETMODIFY, 0, 0)) {
        int n = GetWindowTextLengthW(v->edit);
        if (n == INT_MAX) return -1;
        wchar_t *saved = malloc(((size_t)n + 1) * sizeof(*saved));
        if (!saved || GetWindowTextW(v->edit, saved, n + 1) != n) {
            free(saved);
            return -1;
        }
        int previous = v->table + v->markdown;
        free(v->draft[previous]);
        v->draft[previous] = saved;
    }
    int mode = table + markdown;
    wchar_t *text = v->draft[mode];
    if (!text) text = ocr_text(v, table, markdown);
    if (!text) return -1;
    DWORD style = WS_CHILD | WS_VSCROLL | ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN | ES_NOHIDESEL;
    if (table) style |= WS_HSCROLL | ES_AUTOHSCROLL;
    HWND edit = CreateWindowExW(0, L"EDIT", NULL, style, 0, 0, 1, 1, v->hwnd,
                                (HMENU)(INT_PTR)OCR_EDIT, GetModuleHandleW(NULL), NULL);
    if (!edit) {
        if (!v->draft[mode]) free(text);
        return -1;
    }
    if (v->dark) SetWindowTheme(edit, L"DarkMode_Explorer", NULL);
    SendMessageW(edit, WM_SETFONT, (WPARAM)v->font, FALSE);
    SendMessageW(edit, EM_SETLIMITTEXT, 0, 0);
    if (!SetWindowTextW(edit, text)) {
        if (!v->draft[mode]) free(text);
        DestroyWindow(edit);
        return -1;
    }
    if (v->draft[mode]) {
        v->draft[mode] = NULL;
        SendMessageW(edit, EM_SETMODIFY, TRUE, 0);
    }
    bool focused = v->edit && GetFocus() == v->edit;
    if (v->edit) DestroyWindow(v->edit);
    v->edit = edit;
    v->table = table;
    v->markdown = markdown;
    int width = table && !markdown ? ocr_tabs(v, text) : 0;
    EnableWindow(GetDlgItem(v->hwnd, OCR_COPY), *text != 0);
    free(text);
    HWND mark = GetDlgItem(v->hwnd, OCR_MD);
    if (mark) ShowWindow(mark, table ? SW_SHOWNA : SW_HIDE);
    ocr_layout(v);
    ShowWindow(edit, SW_SHOWNA);
    if (focused) SetFocus(edit);
    RedrawWindow(v->hwnd, NULL, NULL, RDW_INVALIDATE | RDW_ALLCHILDREN);
    return width;
}

/* A side's free rectangle after reserving a gap around the obstacle. */
static RECT ocr_room(RECT bounds, RECT obstacle, int side, int gap) {
    switch (side) {
        case 0: bounds.left = max(bounds.left, obstacle.right + gap); break;
        case 1: bounds.right = min(bounds.right, obstacle.left - gap); break;
        case 2: bounds.top = max(bounds.top, obstacle.bottom + gap); break;
        case 3: bounds.bottom = min(bounds.bottom, obstacle.top - gap); break;
    }
    return bounds;
}

/* Prefer right, then left. A short selection's toolbar can extend past its
 * edge. Fit above or below the toolbar before covering any selected pixels. */
static RECT ocr_position(const win_display_slot_t *slot, RECT box, int w, int h, int gap, int least, int min_h) {
    RECT work = slot->monitor_rect;
    InflateRect(&work, -gap, -gap);
    RECT bar = {0}, badge = {0};
    const int layers[] = {SNIP_LAYER_TOOLBAR, SNIP_LAYER_PROPBAR, SNIP_LAYER_SIZE_BADGE};
    for (int i = 0; i < 3; ++i) {
        const win_layer_t *layer = &slot->layers[layers[i]];
        if (!layer->visible) continue;
        snip_rect_t f = layer->frame;
        RECT r = {f.left, f.top, f.right, f.bottom};
        OffsetRect(&r, slot->monitor_rect.left, slot->monitor_rect.top);
        if (layers[i] == SNIP_LAYER_SIZE_BADGE) badge = r;
        else UnionRect(&bar, &bar, &r);
    }
    bool has_bar = !IsRectEmpty(&bar), has_badge = !IsRectEmpty(&badge);
    w = min(w, work.right - work.left);
    h = min(h, work.bottom - work.top);
    for (int side = 0; side <= 5; ++side) {
        RECT space = ocr_room(work, box, side, gap);
        /* If the whole selection fills the screen, shorten the edit area
         * before covering a command or the dimensions label. */
        int limit = side == 5 ? 8 * gap : min_h;
        int min_w = side == 5 ? 28 * gap : least;
        for (int cut = 4; cut >= (has_bar ? 0 : 4); --cut) {
            RECT strip = ocr_room(space, bar, cut, gap);
            for (int edge = 4; edge >= (has_badge ? 0 : 4); --edge) {
                RECT area = ocr_room(strip, badge, edge, gap);
                int width = min(w, area.right - area.left), height = min(h, area.bottom - area.top);
                if (width < min(w, min_w) || height < min(h, limit)) continue;
                int x = side == 1 || side >= 4 ? area.right - width : box.left;
                int y = side == 3 ? area.bottom - height : box.top;
                x = min(area.right - width, max(area.left, x));
                y = min(area.bottom - height, max(area.top, y));
                RECT result = {x, y, x + width, y + height}, part;
                if (has_bar && IntersectRect(&part, &result, &bar)) continue;
                if (has_badge && IntersectRect(&part, &result, &badge)) continue;
                return result;
            }
        }
    }
    return (RECT){work.right - w, work.top, work.right, work.top + h};
}

static LRESULT CALLBACK ocr_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    ocr_view_t *v = (ocr_view_t *)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if (!v) return DefWindowProcW(hwnd, msg, wp, lp);
    COLORREF bg = v->dark ? RGB(34, 34, 34) : RGB(255, 255, 255);
    COLORREF ink = v->dark ? RGB(241, 241, 241) : RGB(33, 33, 33);
    COLORREF bar = v->dark ? RGB(44, 44, 44) : RGB(243, 243, 243);
    switch (msg) {
        case WM_ERASEBKGND: return 1;
        case WM_CTLCOLOREDIT:
            SetTextColor((HDC)wp, ink);
            SetBkColor((HDC)wp, bg);
            SetDCBrushColor((HDC)wp, bg);
            return (LRESULT)GetStockObject(DC_BRUSH);
        case WM_DRAWITEM: {
            DRAWITEMSTRUCT *d = (DRAWITEMSTRUCT *)lp;
            bool on = (d->CtlID == OCR_TABLE && v->table) || (d->CtlID == OCR_MD && v->markdown);
            bool pressed = (d->itemState & ODS_SELECTED) != 0;
            bool copy = d->CtlID == OCR_COPY && !(d->itemState & ODS_DISABLED);
            HDC dc = d->hDC;
            RECT r = d->rcItem;
            int saved = SaveDC(dc);
            SetDCBrushColor(dc, bar);
            FillRect(dc, &r, GetStockObject(DC_BRUSH));
            COLORREF accent = v->dark ? RGB(93, 169, 244) : RGB(0, 103, 192);
            SetDCBrushColor(dc, pressed ? (v->dark ? RGB(92, 92, 92) : RGB(203, 217, 229)) :
                                copy ? accent : on ? (v->dark ? RGB(37, 78, 110) : RGB(210, 234, 252)) : bg);
            SelectObject(dc, GetStockObject(DC_BRUSH));
            SelectObject(dc, GetStockObject(NULL_PEN));
            int radius = ocr_px(v, 8);
            RoundRect(dc, r.left, r.top, r.right, r.bottom, radius, radius);
            SelectObject(dc, v->font);
            SetBkMode(dc, TRANSPARENT);
            SetTextColor(dc, copy && !pressed ? (v->dark ? RGB(12, 20, 26) : RGB(255, 255, 255)) : ink);
            wchar_t label[32];
            GetWindowTextW(d->hwndItem, label, ARRAYSIZE(label));
            DrawTextW(dc, label, -1, &r, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            RestoreDC(dc, saved);
            return TRUE;
        }
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            RECT r;
            GetClientRect(hwnd, &r);
            SetDCBrushColor(dc, bg);
            FillRect(dc, &r, GetStockObject(DC_BRUSH));
            r.top = r.bottom - ocr_px(v, 44);
            SetDCBrushColor(dc, bar);
            FillRect(dc, &r, GetStockObject(DC_BRUSH));
            if (!v->len) {
                HGDIOBJ old = SelectObject(dc, v->font);
                SetBkMode(dc, TRANSPARENT);
                SetTextColor(dc, ink);
                r.left += ocr_px(v, 10);
                r.right -= ocr_px(v, 100);
                win_label_t text;
                DrawTextW(dc, win_label(text, WL_NO_TEXT_WAS_RECOGNIZED), -1, &r,
                          DT_SINGLELINE | DT_VCENTER | DT_LEFT | DT_NOPREFIX | DT_END_ELLIPSIS);
                SelectObject(dc, old);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_SETCURSOR:
            /* Keep the capture owner's tool cursor out of the native EDIT
             * and its scrollbars. A detached result keeps window resize cursors. */
            if (LOWORD(lp) == HTCLIENT) {
                SetCursor(LoadCursorW(NULL, (HWND)wp == v->edit ? IDC_IBEAM : IDC_ARROW));
                return TRUE;
            }
            if (v->owner) {
                SetCursor(LoadCursorW(NULL, LOWORD(lp) == HTCAPTION ? IDC_SIZEALL : IDC_ARROW));
                return TRUE;
            }
            break;
        case WM_NCHITTEST:
            if (v->owner && v->len) {
                POINT p = {(short)LOWORD(lp), (short)HIWORD(lp)};
                ScreenToClient(hwnd, &p);
                RECT r;
                GetClientRect(hwnd, &r);
                if (p.y >= r.bottom - ocr_px(v, 44) &&
                    ChildWindowFromPointEx(hwnd, p, CWP_SKIPINVISIBLE) == hwnd) return HTCAPTION;
            }
            break;
        case WM_SIZE: ocr_layout(v); return 0;
        case WM_DPICHANGED: {
            RECT *r = (RECT *)lp;
            ocr_font(v, HIWORD(wp));
            SetWindowPos(hwnd, NULL, r->left, r->top, r->right - r->left, r->bottom - r->top,
                         SWP_NOZORDER | SWP_NOACTIVATE);
            return 0;
        }
        case WM_COMMAND:
            if (LOWORD(wp) == OCR_EDIT && HIWORD(wp) == EN_CHANGE) {
                EnableWindow(GetDlgItem(hwnd, OCR_COPY), GetWindowTextLengthW((HWND)lp) != 0);
                return 0;
            }
            if (HIWORD(wp) != BN_CLICKED) break;
            switch (LOWORD(wp)) {
                case OCR_COPY: ocr_copy(v); return 0;
                case OCR_TABLE: ocr_edit(v, !v->table, false); return 0;
                case OCR_MD: ocr_edit(v, true, !v->markdown); return 0;
            }
            break;
        case WM_CLOSE: ocr_close(v, false); return 0;
        case WM_NCDESTROY:
            if (capture_ocr == hwnd) capture_ocr = NULL;
            --ocr_windows;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            if (v->font) DeleteObject(v->font);
            for (size_t i = 0; i < ARRAYSIZE(v->draft); ++i) free(v->draft[i]);
            free(v);
            break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* Scope accelerators to the active capture or its own OCR controls. */
bool win_ocr_key(MSG *msg) {
    if (msg->message != WM_KEYDOWN || !ocr_class) return false;
    HWND root = GetAncestor(msg->hwnd, GA_ROOT);
    HWND panel = root;
    if (capture_ocr && root) {
        HWND owner = GetWindow(capture_ocr, GW_OWNER);
        /* Keyboard focus can remain on the first overlay after a monitor change. */
        if (owner && GetClassLongPtrW(root, GCW_ATOM) == GetClassLongPtrW(owner, GCW_ATOM)) panel = capture_ocr;
    }
    if (!panel || GetClassLongPtrW(panel, GCW_ATOM) != ocr_class) return false;
    ocr_view_t *v = (ocr_view_t *)GetWindowLongPtrW(panel, GWLP_USERDATA);
    if (!v) return false;
    bool ctrl = GetKeyState(VK_CONTROL) < 0;
    if (msg->wParam == VK_ESCAPE) ocr_close(v, false);
    else if (msg->wParam == VK_RETURN && ctrl) ocr_copy(v);
    else if (msg->wParam == 'A' && ctrl && msg->hwnd == v->edit) SendMessageW(v->edit, EM_SETSEL, 0, -1);
    else if (msg->wParam == VK_TAB && GetDlgItem(panel, OCR_TABLE)) {
        if (!(msg->lParam & (1u << 30))) ocr_edit(v, true, v->table && !v->markdown);
    } else return false;
    return true;
}

static void ocr_open(win_context_t *win, win_display_slot_t *slot, snip_rect_t region, const char *text, size_t len) {
    if (!win || !text || len > 16 * 1024 * 1024) return;
    if (!ocr_class) {
        WNDCLASSEXW wc = { .cbSize = sizeof(wc), .style = CS_DROPSHADOW, .lpfnWndProc = ocr_wnd_proc,
                          .hInstance = win->instance, .hCursor = LoadCursorW(NULL, IDC_ARROW),
                          .lpszClassName = L"sniplite_next.ocr" };
        ocr_class = RegisterClassExW(&wc);
        if (!ocr_class) return;
    }
    HWND owner = slot ? slot->overlay_hwnd : NULL;
    win_label_t label;
    const wchar_t *title = win_label(label, WL_RECOGNIZED_TEXT);
    UINT dpi = owner ? GetDpiForWindow(owner) : GetDpiForSystem();
    HWND hwnd = CreateWindowExW(WS_EX_TOPMOST | (owner ? WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE : 0),
        MAKEINTATOM(ocr_class), title, WS_CLIPCHILDREN | (owner ? WS_POPUP : WS_OVERLAPPEDWINDOW),
        owner ? slot->monitor_rect.left : CW_USEDEFAULT, owner ? slot->monitor_rect.top : CW_USEDEFAULT,
        MulDiv(520, dpi, 96), MulDiv(340, dpi, 96), owner, NULL, win->instance, NULL);
    if (!hwnd) return;
    ocr_view_t *v = calloc(1, sizeof(*v) + len + 1);
    if (!v) {
        DestroyWindow(hwnd);
        return;
    }
    v->hwnd = hwnd;
    ++ocr_windows;
    v->owner = owner;
    v->anchor = ocr_anchor;
    v->dark = snip_core_is_dark_theme();
    v->len = len;
    memcpy(v->text, text, len);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)v);
    v->dpi = dpi;
    int round = 2, dark = v->dark;
    DwmSetWindowAttribute(hwnd, 33, &round, sizeof(round));
    DwmSetWindowAttribute(hwnd, 20, &dark, sizeof(dark));
    int gap = ocr_px(v, 8), least = ocr_px(v, 340), width = least;
    {
        bool table = memchr(text, '\t', len) != NULL;
        static const uint16_t labels[] = {WL_COPY, WL_TABLE, WL_MARKDOWN};
        for (int i = 0; i < (table ? 3 : 1); i++) {
            HWND button = CreateWindowExW(0, L"BUTTON", win_label(label, labels[i]), WS_CHILD | WS_VISIBLE | BS_OWNERDRAW,
                0, 0, 1, 1, hwnd, (HMENU)(INT_PTR)(OCR_COPY + i), win->instance, NULL);
            if (!button) {
                DestroyWindow(hwnd);
                return;
            }
        }
        int columns = ocr_edit(v, table, false);
        if (columns < 0) {
            DestroyWindow(hwnd);
            return;
        }
        width = max(least, min(ocr_px(v, 680), columns + ocr_px(v, 40)));
    }
    if (owner) {
        RECT box = {region.left, region.top, region.right, region.bottom};
        OffsetRect(&box, slot->monitor_rect.left, slot->monitor_rect.top);
        int height = max(ocr_px(v, 220), box.bottom - box.top);
        RECT pos = ocr_position(slot, box, width, height, gap, least, ocr_px(v, 220));
        capture_ocr = hwnd;
        SetWindowPos(hwnd, HWND_TOPMOST, pos.left, pos.top, pos.right - pos.left, pos.bottom - pos.top,
                     SWP_NOACTIVATE | SWP_SHOWWINDOW);
    } else {
        ShowWindow(hwnd, SW_SHOW);
        SetFocus(v->edit);
    }
}

void win_ocr_panel(void *ctx, int32_t display, snip_rect_t region, const char *text, size_t len) {
    if (capture_ocr) DestroyWindow(capture_ocr);
    win_context_t *win = ctx;
    if (!text || !win || display < 0 || display >= win->display_count || !win->slots[display].overlay_hwnd) return;
    if (len || win->ocr_delivering) ocr_open(win, &win->slots[display], region, text, len);
}

void win_ocr_show_result(void *ctx, const char *text, size_t len) {
    if (len) ocr_open(ctx, NULL, (snip_rect_t){0}, text, len);
}

/* Non-activating bars do not receive the foreground app's Alt events.
 * Watch the modifier only while the pointer is over a bar. The timer also
 * tracks drags outside a background window, where capture is limited. */
bool win_bar_drag(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, win_bar_drag_t *drag) {
    enum { TIMER_DRAG = 3 };
    if (msg == WM_CAPTURECHANGED || msg == WM_CANCELMODE || (msg == WM_SHOWWINDOW && !wp)) {
        drag->active = false;
        return false;
    }
    bool tick = msg == WM_TIMER && wp == TIMER_DRAG;
    if (!tick && msg != WM_MOUSEMOVE && msg != WM_SETCURSOR && msg != WM_LBUTTONDOWN && msg != WM_LBUTTONUP) return false;
    if (msg == WM_SETCURSOR && LOWORD(lp) != HTCLIENT) return false;
    POINT pt;
    if (!GetCursorPos(&pt)) return false;
    if (tick && !drag->active && WindowFromPoint(pt) != hwnd) {
        KillTimer(hwnd, TIMER_DRAG);
        drag->tracking = drag->move_cursor = false;
        return true;
    }
    if (!drag->tracking) drag->tracking = SetTimer(hwnd, TIMER_DRAG, 32, NULL) != 0;
    bool alt = (msg == WM_LBUTTONDOWN ? GetKeyState(VK_MENU) : GetAsyncKeyState(VK_MENU)) < 0;
    if (msg == WM_LBUTTONDOWN && alt) {
        drag->grab = (POINT){ (short)LOWORD(lp), (short)HIWORD(lp) };
        drag->active = true;
        SetCapture(hwnd);
    }
    bool active = drag->active;
    if (active && msg != WM_SETCURSOR) {
        RECT r;
        GetWindowRect(hwnd, &r);
        int x = pt.x - drag->grab.x, y = pt.y - drag->grab.y;
        if (msg == WM_LBUTTONUP || (tick && GetAsyncKeyState(VK_LBUTTON) >= 0)) {
            drag->active = false;
            if (GetCapture() == hwnd) ReleaseCapture();
            MONITORINFO mi = { .cbSize = sizeof(mi) };
            if (GetMonitorInfoW(MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST), &mi)) {
                RECT a = mi.rcWork;
                x = max(a.left, min(x, a.right - (r.right - r.left)));
                y = max(a.top, min(y, a.bottom - (r.bottom - r.top)));
            }
        }
        if (r.left != x || r.top != y) {
            drag->placed = true;
            SetWindowPos(hwnd, NULL, x, y, 0, 0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOZORDER);
        }
    }
    if (drag->active || (alt && (msg != WM_LBUTTONUP || active) && GetCapture() != hwnd)) {
        if (!drag->move_cursor || msg == WM_SETCURSOR) SetCursor(LoadCursorW(NULL, IDC_SIZEALL));
        drag->move_cursor = true;
        return true;
    }
    if (drag->move_cursor) {
        drag->move_cursor = false;
        if (msg != WM_SETCURSOR) SendMessageW(hwnd, WM_SETCURSOR, (WPARAM)hwnd, HTCLIENT);
        /* Recheck the stationary pointer after the drag handler clears hover. */
        if (msg != WM_MOUSEMOVE && ScreenToClient(hwnd, &pt))
            PostMessageW(hwnd, WM_MOUSEMOVE, 0, MAKELPARAM(pt.x, pt.y));
    }
    return active;
}

/* The guide is outside the selected rectangle. Only the control panel receives
 * input; wheel events continue to reach the original application. */
static struct {
    HWND guide, preview, panel, target;
    DWORD pid, save_key;
    snip_long_bar_t bar;
    win_bar_drag_t drag;
    snip_rect_t region;
    int32_t display;
    RECT area;
    int w, h, thumb_w, thumb_h, quiet, previous, misses, wheel_parts;
    HDC dc;
    HBITMAP dib;
    uint32_t *pixels, *scratch;
    bool busy, disconnected, cancel_key, copy_key;
} scrolling;

/* An error over a paused strip would become new pixels when capture resumes.
 * Prefer free space near the strip, keeping its buttons and preview usable. */
static bool place_long_notice(POINT *at, RECT work, int w, int h, int gap) {
    RECT r = scrolling.area, panel = {0}, preview = {0}, hit;
    GetWindowRect(scrolling.panel, &panel);
    if (scrolling.preview) GetWindowRect(scrolling.preview, &preview);
    POINT spots[] = {*at, {at->x, r.top - gap - h}, {at->x, r.bottom + gap},
                     {r.left - gap - w, at->y}, {r.right + gap, at->y}};
    for (int i = 0; i < ARRAYSIZE(spots); ++i) {
        POINT p = spots[i];
        RECT box = {p.x, p.y, p.x + w, p.y + h};
        if (p.x < work.left || p.y < work.top || box.right > work.right || box.bottom > work.bottom ||
            IntersectRect(&hit, &box, &r) || IntersectRect(&hit, &box, &panel) || IntersectRect(&hit, &box, &preview)) continue;
        *at = p;
        return true;
    }
    return false;
}

static bool long_grab(void) {
    HDC screen = GetDC(NULL);
    if (!screen) return false;
    bool ok = BitBlt(scrolling.dc, 0, 0, scrolling.w, scrolling.h, screen,
                     scrolling.area.left, scrolling.area.top, SRCCOPY) != FALSE;
    ReleaseDC(NULL, screen);
    if (!ok || !GdiFlush()) return false;
    win_opaque(scrolling.pixels, (size_t)scrolling.w * scrolling.h);
    return true;
}

static void long_hotkeys(bool enable) {
    HWND panel = scrolling.panel;
    if (!panel) return;
    if (enable) win_record_shortcuts(false);
    enable = enable && !win_prefs_active();
    if (enable) {
        if (!scrolling.cancel_key) scrolling.cancel_key = RegisterHotKey(panel, SNIP_LONG_CANCEL, MOD_NOREPEAT, VK_ESCAPE);
        if (!scrolling.copy_key) scrolling.copy_key = RegisterHotKey(panel, SNIP_LONG_COPY, MOD_NOREPEAT, VK_RETURN);
    } else {
        if (scrolling.cancel_key) UnregisterHotKey(panel, SNIP_LONG_CANCEL);
        if (scrolling.copy_key) UnregisterHotKey(panel, SNIP_LONG_COPY);
        scrolling.cancel_key = scrolling.copy_key = false;
    }
    scrolling.save_key = win_long_save(panel, enable);
}

/* The active dialog owns Enter and Esc. A live recording keeps Pause. */
void win_bar_refresh_shortcuts(void) {
    if (!scrolling.panel) win_record_shortcuts(true);
    else if (!scrolling.busy) long_hotkeys(true);
}

bool win_long_active(void) {
    return scrolling.panel != NULL;
}

void win_long_cancel(void) {
    if (scrolling.busy) return;
    scrolling.busy = true;
    long_hotkeys(false);
    if (scrolling.panel) DestroyWindow(scrolling.panel);
    if (scrolling.guide) DestroyWindow(scrolling.guide);
    if (scrolling.preview) DestroyWindow(scrolling.preview);
    if (scrolling.dc) DeleteDC(scrolling.dc);
    if (scrolling.dib) DeleteObject(scrolling.dib);
    free(scrolling.scratch);
    snip_core_stitch_cancel();
    memset(&scrolling, 0, sizeof(scrolling));
    win_record_shortcuts(true);
}

/* The long editor uses the same transparent surface and full-size export
 * path as a scaled pin, but has no backing window to hide or restore. */
static bool edit_stitch(void) {
    stitch_monitor = MonitorFromRect(&scrolling.area, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info = { .cbSize = sizeof(info) };
    if (!GetMonitorInfoW(stitch_monitor, &info)) return false;
    RECT r = info.rcMonitor;
    stitch_scale = GetDpiForWindow(scrolling.panel) / 96.0f;
    stitch_pixels = snip_core_stitch_source(r.right - r.left, r.bottom - r.top, &editing_frame, &stitch_size);
    if (!stitch_pixels) return false;
    if (snip_core_stitch_finish(SNIP_LONG_EDIT - 1, scrolling.display, editing_frame)) return true;
    stitch_pixels = NULL;
    return false;
}

static void long_close(snip_exit_source_t source) {
    scrolling.busy = true;
    long_hotkeys(false);
    bool leave = snip_core_stitch_can_leave(source);
    scrolling.busy = false;
    if (leave) win_long_cancel();
    else long_hotkeys(true);
}

/* Resume a cancelled Save As without losing rows or grabbing the dialog itself. */
static bool long_tick(void);

static void long_command(int id) {
    HWND panel = scrolling.panel;
    if (!panel || scrolling.busy || !id) return;
    snip_long_bar_t *bar = &scrolling.bar;
    if (id == SNIP_LONG_AUTO) {
        if (bar->automatic == 2) {
            KillTimer(panel, 2);
            bar->automatic = 1;
        } else if (scrolling.target && SetTimer(panel, 2, 1100, NULL)) {
            scrolling.wheel_parts = scrolling.h < 160 * bar->scale ? 4 : scrolling.h < 320 * bar->scale ? 2 : 1;
            scrolling.misses = 0;
            scrolling.previous = -1;
            bar->automatic = 2;
        }
        InvalidateRect(panel, NULL, FALSE);
        return;
    }
    if (id == SNIP_LONG_CANCEL) {
        long_close(SNIP_EXIT_CLOSE);
        return;
    }
    scrolling.busy = true;
    long_hotkeys(false);
    KillTimer(panel, 2);
    if (bar->automatic == 2) bar->automatic = 1;
    /* A retry can arrive before the previous error fades. On desktops
     * without capture exclusion, clear it before taking the final sample. */
    win_notice_clear();
    bool sampled = long_tick();
    if (!sampled || bar->partial) {
        scrolling.busy = false;
        long_hotkeys(true);
        if (!sampled) {
            win_label_t text;
            win_notice(win_label(text, WL_CAPTURE_FAILED_TRY_AGAIN), 1400);
        }
        return;
    }
    ShowWindow(panel, SW_HIDE);
    bool ok = id == SNIP_LONG_EDIT ? edit_stitch() : snip_core_stitch_finish(id - 1, scrolling.display, scrolling.region);
    scrolling.busy = false;
    if (ok) {
        win_long_cancel();
    } else {
        ShowWindow(panel, SW_SHOWNA);
        long_hotkeys(true);
    }
}

/* The status area toggles automatic scrolling. Never move the pointer or
 * redirect a wheel step to another window when the user switches tasks. */
static void long_step(void) {
    snip_long_bar_t *bar = &scrolling.bar;
    if (bar->automatic != 2) return;
    POINT pt = {scrolling.area.left + scrolling.w / 2, scrolling.area.top + scrolling.h * 2 / 3};
    HWND child = WindowFromPoint(pt);
    HWND root = GetAncestor(child, GA_ROOT);
    DWORD pid = 0;
    if (!child || root != scrolling.target || root != GetForegroundWindow() ||
        !GetWindowThreadProcessId(root, &pid) || pid != scrolling.pid || bar->lost || bar->full) {
        long_command(SNIP_LONG_AUTO);
        return;
    }
    if (bar->partial) return;
    scrolling.misses = scrolling.previous == bar->rows ? scrolling.misses + 1 : 0;
    scrolling.previous = bar->rows;
    if (scrolling.previous < 0 && scrolling.wheel_parts > 1) SetTimer(scrolling.panel, 2, 550, NULL);
    /* Small views need overlap. Let controls that accumulate fractional
     * wheel ticks receive a full detent before deciding the page is stuck. */
    if (scrolling.wheel_parts > 1 && scrolling.misses >= scrolling.wheel_parts && bar->rows == scrolling.h) {
        /* Some controls discard fractional ticks entirely. */
        scrolling.wheel_parts = 1;
        scrolling.misses = 0;
        SetTimer(scrolling.panel, 2, 1100, NULL);
    }
    if (scrolling.misses >= scrolling.wheel_parts + 1 ||
        !PostMessageW(child, WM_MOUSEWHEEL, MAKEWPARAM(0, -WHEEL_DELTA / scrolling.wheel_parts), MAKELPARAM(pt.x, pt.y))) {
        long_command(SNIP_LONG_AUTO);
        if (bar->rows == scrolling.h) bar->automatic = 3;
    } else if (scrolling.quiet >= 12) {
        scrolling.quiet = 0;
        SetTimer(scrolling.panel, 1, 30, NULL);
    }
}

/* Refresh only after a successful read. Back off while the page is still. */
static bool long_tick(void) {
    snip_long_bar_t old = scrolling.bar;
    if (scrolling.disconnected || old.full) return true;
    if ((notice && notice_blocks_strip) || !long_grab()) return false;
    snip_core_stitch_feed(scrolling.pixels, scrolling.w);
    snip_long_bar_t *bar = &scrolling.bar;
    snip_core_stitch_bar(bar, -1, -1, NULL);
    /* A scroll before our first wheel tick is manual. Do not add a
     * second step while the user is already controlling the page. */
    if (bar->automatic == 2 && scrolling.previous < 0 && old.rows != bar->rows)
        long_command(SNIP_LONG_AUTO);
    if (old.rows == bar->rows && old.position == bar->position && old.paint_revision == bar->paint_revision &&
        old.lost == bar->lost && old.full == bar->full && old.partial == bar->partial) {
        if (++scrolling.quiet == 12) SetTimer(scrolling.panel, 1, 120, NULL);
        return true;
    }
    if (scrolling.quiet >= 12) SetTimer(scrolling.panel, 1, 30, NULL);
    scrolling.quiet = 0;
    if (bar->full) KillTimer(scrolling.panel, 1);
    InvalidateRect(scrolling.panel, NULL, FALSE);
    if (scrolling.preview) InvalidateRect(scrolling.preview, NULL, FALSE);
    return true;
}

static LRESULT CALLBACK long_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    snip_long_bar_t *bar = &scrolling.bar;
    if (msg == WM_PAINT) {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(hwnd, &ps);
        if (hwnd == scrolling.guide) {
            SetDCBrushColor(dc, RGB(26, 140, 255));
            FillRect(dc, &ps.rcPaint, GetStockObject(DC_BRUSH));
        } else if (!scrolling.busy && scrolling.scratch) {
            int w = bar->width, h = bar->height;
            if (hwnd == scrolling.preview) {
                w = scrolling.thumb_w;
                h = scrolling.thumb_h;
                snip_core_stitch_preview(scrolling.scratch, w, h);
            } else {
                snip_core_stitch_bar(bar, -1, -1, scrolling.scratch);
            }
            BITMAPINFO info = {0};
            info.bmiHeader = (BITMAPINFOHEADER){sizeof(BITMAPINFOHEADER), w, -h, 1, 32, BI_RGB, 0, 0, 0, 0, 0};
            SetDIBitsToDevice(dc, 0, 0, w, h, 0, 0, 0, h, scrolling.scratch, &info, DIB_RGB_COLORS);
        }
        EndPaint(hwnd, &ps);
        return 0;
    }
    if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (msg == WM_NCHITTEST && hwnd != scrolling.panel) return HTTRANSPARENT;
    if (msg == WM_CLOSE && scrolling.busy) return 0;
    if (hwnd != scrolling.panel || (scrolling.busy && msg != WM_DISPLAYCHANGE)) return DefWindowProcW(hwnd, msg, wp, lp);
    if (win_bar_drag(hwnd, msg, wp, lp, &scrolling.drag)) {
        if (bar->hover) {
            bar->hover = 0;
            InvalidateRect(hwnd, NULL, FALSE);
        }
        return TRUE;
    }
    switch (msg) {
    case WM_TIMER:
        /* Do not stitch Preferences into a page behind it. */
        if (wp == 1 && !win_prefs_active()) long_tick();
        if (wp == 2) long_step();
        return 0;
    case WM_HOTKEY:
        if (wp == SNIP_LONG_CANCEL && scrolling.cancel_key) long_close(SNIP_EXIT_ESC);
        else if ((wp == SNIP_LONG_COPY && scrolling.copy_key) ||
                 (wp == SNIP_LONG_SAVE && scrolling.save_key && scrolling.save_key == (DWORD)lp))
            long_command((int)wp);
        return 0;
    case WM_CLOSE:
        long_close(SNIP_EXIT_CLOSE);
        return 0;
    case WM_DISPLAYCHANGE:
        /* Keep the stitched pixels available after an unplug or resolution
         * change. Old desktop coordinates cannot safely be sampled again. */
        KillTimer(hwnd, 1);
        KillTimer(hwnd, 2);
        scrolling.disconnected = true;
        snip_core_stitch_detach();
        bar->partial = false;
        scrolling.target = NULL;
        bar->automatic = 0;
        ShowWindow(scrolling.guide, SW_HIDE);
        if (scrolling.preview) ShowWindow(scrolling.preview, SW_HIDE);
        SetWindowPos(hwnd, NULL, max(0, (GetSystemMetrics(SM_CXSCREEN) - bar->width) / 2),
                     max(0, (GetSystemMetrics(SM_CYSCREEN) - bar->height) / 2),
                     0, 0, SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER);
        InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    case WM_MOUSELEAVE:
    case WM_CAPTURECHANGED:
        if (msg == WM_CAPTURECHANGED) bar->down = 0;
        bar->hover = 0;
        InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONUP:
    case WM_MOUSEMOVE: {
        int hit = snip_core_stitch_bar(bar, (short)LOWORD(lp), (short)HIWORD(lp), NULL);
        if (hit != bar->hover || msg != WM_MOUSEMOVE) {
            bar->hover = hit;
            InvalidateRect(hwnd, NULL, FALSE);
        }
        if (msg == WM_LBUTTONDOWN && hit) {
            bar->down = hit;
            SetCapture(hwnd);
        } else if (msg == WM_LBUTTONUP) {
            int down = bar->down;
            bar->down = 0;
            if (GetCapture() == hwnd) ReleaseCapture();
            if (hit && down == hit) long_command(hit);
        } else if (msg == WM_MOUSEMOVE) {
            TRACKMOUSEEVENT track = { sizeof(track), TME_LEAVE, hwnd, 0 };
            TrackMouseEvent(&track);
        }
        return 0;
    }
    default:
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

static HWND long_window(win_context_t *win, int x, int y, int w, int h, DWORD style) {
    return CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | style,
                           L"sniplite_next.long_bar", L"", WS_POPUP, x, y, w, h,
                           NULL, NULL, win->instance, NULL);
}

bool win_long_capture_start(void *ctx, int32_t display_index, snip_rect_t region) {
    win_context_t *win = ctx;
    if (!win || scrolling.busy || scrolling.panel || display_index < 0 || display_index >= win->captured_count) return false;
    win_display_slot_t *slot = &win->slots[display_index];
    RECT m = slot->monitor_rect;
    RECT r = {m.left + region.left, m.top + region.top, m.left + region.right, m.top + region.bottom};
    int w = r.right - r.left, h = r.bottom - r.top;
    if (w < 16 || h < 16 || r.left < m.left || r.top < m.top || r.right > m.right || r.bottom > m.bottom) return false;
    scrolling.area = r;
    scrolling.w = w;
    scrolling.h = h;
    scrolling.region = region;
    scrolling.display = display_index;
    scrolling.dib = win_bitmap(w, h, &scrolling.pixels);
    scrolling.dc = CreateCompatibleDC(NULL);
    DwmFlush();
    if (!scrolling.dib || !scrolling.dc || !SelectObject(scrolling.dc, scrolling.dib) ||
        !long_grab() || !snip_core_stitch_begin(w, h, scrolling.pixels, w)) goto fail;

    WNDCLASSEXW wc = {0};
    wc.cbSize = sizeof(wc);
    wc.hInstance = win->instance;
    wc.lpfnWndProc = long_proc;
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.lpszClassName = L"sniplite_next.long_bar";
    if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) goto fail;

    POINT center = {r.left + w / 2, r.top + h * 2 / 3};
    HWND target = GetAncestor(WindowFromPoint(center), GA_ROOT);
    if (target && GetWindowThreadProcessId(target, &scrolling.pid) && scrolling.pid != GetCurrentProcessId()) {
        scrolling.target = target;
        scrolling.bar.automatic = 1;
    }
    snip_long_bar_t *bar = &scrolling.bar;
    bar->scale = min(slot->scale_factor, (m.right - m.left) / 462.f);
    snip_core_stitch_bar(bar, -1, -1, NULL);
    int gap = max(4, (int)(8 * bar->scale));
    int edge = max(2, (int)(2 * bar->scale));
    int bx = max(m.left, min(r.right - bar->width, m.right - bar->width));
    int by = r.bottom + gap;
    if (by + bar->height > m.bottom) by = r.top - gap - bar->height;
    if (by < m.top) {
        by = max(m.top, min(m.bottom - bar->height, r.bottom - bar->height - gap));
        if (r.right + gap + bar->width <= m.right) bx = r.right + gap;
        else if (r.left - gap - bar->width >= m.left) bx = r.left - gap - bar->width;
    }
    scrolling.panel = long_window(win, bx, by, bar->width, bar->height, WS_EX_LAYERED);
    if (!scrolling.panel || !SetLayeredWindowAttributes(scrolling.panel, 0, 255, LWA_ALPHA)) goto fail;
    RECT rect = {bx, by, bx + bar->width, by + bar->height}, overlap;
    SetWindowDisplayAffinity(scrolling.panel, WDA_EXCLUDEFROMCAPTURE);
    scrolling.guide = long_window(win, r.left - edge, r.top - edge, w + 2 * edge, h + 2 * edge,
                                  WS_EX_LAYERED | WS_EX_TRANSPARENT);
    if (!scrolling.guide) goto fail;
    HRGN frame = CreateRectRgn(0, 0, w + 2 * edge, h + 2 * edge);
    HRGN inner = CreateRectRgn(edge, edge, w + edge, h + edge);
    bool framed = frame && inner && CombineRgn(frame, frame, inner, RGN_DIFF) != ERROR &&
                  SetWindowRgn(scrolling.guide, frame, FALSE);
    if (inner) DeleteObject(inner);
    if (!framed && frame) DeleteObject(frame);
    if (!framed || !SetLayeredWindowAttributes(scrolling.guide, 0, 255, LWA_ALPHA)) goto fail;

    int tw = min((int)(132 * bar->scale), max(m.right - r.right, r.left - m.left) - 2 * gap);
    int tx = r.right + gap + tw <= m.right ? r.right + gap : r.left - gap - tw;
    RECT strip = {tx, r.top, tx + tw, r.bottom};
    if (tw >= 48 && h >= 48 && !IntersectRect(&overlap, &strip, &rect)) {
        scrolling.preview = long_window(win, tx, r.top, tw, h, WS_EX_TRANSPARENT);
        scrolling.thumb_w = tw;
        scrolling.thumb_h = h;
    }
    size_t size = max((size_t)bar->width * bar->height, (size_t)scrolling.thumb_w * scrolling.thumb_h);
    scrolling.scratch = malloc(size * sizeof(uint32_t));
    if (!scrolling.scratch || !SetTimer(scrolling.panel, 1, 30, NULL)) goto fail;
    ShowWindow(scrolling.guide, SW_SHOWNA);
    if (scrolling.preview) ShowWindow(scrolling.preview, SW_SHOWNA);
    ShowWindow(scrolling.panel, SW_SHOWNA);
    long_hotkeys(true);
    if (scrolling.target && scrolling.target == GetForegroundWindow()) long_command(SNIP_LONG_AUTO);
    return true;
fail:
    win_long_cancel();
    return false;
}

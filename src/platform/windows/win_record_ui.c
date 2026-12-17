/*
 * win_record_ui.c
 *
 * The UI thread owns the editable frame, countdown and toolbar. The worker
 * keeps a fixed frame size and reads the new origin between frames.
 */

#include "win_media.h"
#include "win_labels.h"
#include <shlobj.h>
#include <windowsx.h>

enum { EDGE_L = 1, EDGE_T = 2, EDGE_R = 4, EDGE_B = 8, MOVE_FRAME = 15 };
enum { TIMER_RECORD = 2, TIMER_PAN = 4, REC_WM_DONE = WM_APP + 22 };

typedef struct {
    HWND guide_hwnd, bar_hwnd, popup, pan;
    LONG64 origin;
    HANDLE stop, pause, changed, worker;
    RecParams params;
    RecOutput output;
    WCHAR destination[MAX_PATH];
    int folder_len;
    snip_record_bar_t bar;
    win_bar_drag_t drag;
    RECT monitor, work, selection, region, drag_rect;
    POINT drag_point;
    float scale;
    LONG cursor, mute, complete;
    int edges, frame_t, remaining;
    ULONGLONG start, paused_at, delay;
    bool discard, started, dialog, border, panning, copy_mode, copy_done, show_toolbar;
    UINT shortcuts;
    HRESULT result;
    bool published;
    HFONT font;
    win_label_t text;
    uint32_t *tip_pixels;
    size_t tip_capacity;
    HBRUSH stripe;
    uint32_t *pixels;
    size_t capacity;
} win_rec_state_t;

static win_rec_state_t g_rec;
static bool pause_allowed;

static int px(int n) { return lroundf(n * g_rec.scale); }
static bool ready(void) { return !g_rec.bar.live && !g_rec.delay; }
static void rec_action(int id);
static void rec_copy(void);
static void rec_cancel_or_discard(void);

/* A nested screenshot owns Enter and Esc until its last editor closes.
 * Restore the bindings for the current stage, even if recording started
 * or finished while the screenshot was active. */
void win_record_shortcuts(bool enable) {
    HWND bar = g_rec.bar_hwnd;
    if (!bar) return;
    enable = enable && !snip_core_is_capturing() && !win_long_active();
    if (g_rec.bar.live) enable = enable && pause_allowed && !g_rec.bar.finishing && !g_rec.dialog;
    else if (win_prefs_active()) enable = false;
    if (!!g_rec.shortcuts == enable) return;
    if (!enable) {
        UnregisterHotKey(bar, SNIP_REC_START);
        UnregisterHotKey(bar, SNIP_REC_CANCEL);
        UnregisterHotKey(bar, SNIP_REC_PAUSE);
        g_rec.shortcuts = 0;
    } else if (g_rec.bar.live) {
        if (RegisterHotKey(bar, SNIP_REC_PAUSE, MOD_CONTROL | MOD_SHIFT | MOD_NOREPEAT, 'P'))
            g_rec.shortcuts = 1u << SNIP_REC_PAUSE;
    } else {
        if (RegisterHotKey(bar, SNIP_REC_START, MOD_NOREPEAT, VK_RETURN))
            g_rec.shortcuts |= 1u << SNIP_REC_START;
        if (RegisterHotKey(bar, SNIP_REC_CANCEL, MOD_NOREPEAT, VK_ESCAPE))
            g_rec.shortcuts |= 1u << SNIP_REC_CANCEL;
    }
}

/* Release the temporary binding before the daemon registers user keys. */
void win_record_sync_pause(bool allowed) {
    pause_allowed = allowed;
    if (g_rec.bar.live) win_record_shortcuts(allowed);
}

static void win_rec_cleanup(void) {
    if (g_rec.worker) CloseHandle(g_rec.worker);
    if (g_rec.stop) CloseHandle(g_rec.stop);
    if (g_rec.pause) CloseHandle(g_rec.pause);
    if (g_rec.changed) CloseHandle(g_rec.changed);
    if (g_rec.pan) DestroyWindow(g_rec.pan);
    if (g_rec.popup) DestroyWindow(g_rec.popup);
    if (g_rec.guide_hwnd) DestroyWindow(g_rec.guide_hwnd);
    if (g_rec.bar_hwnd) {
        win_record_shortcuts(false);
        DestroyWindow(g_rec.bar_hwnd);
    }
    if (g_rec.font) DeleteObject(g_rec.font);
    if (g_rec.stripe) DeleteObject(g_rec.stripe);
    free(g_rec.tip_pixels);
    free(g_rec.pixels);
    g_rec = (win_rec_state_t){0};
}

static int fit(int pos, int low, int high, int size) {
    int margin = px(4);
    return CLAMPI(pos, low + margin, MAXI(low + margin, high - size - margin));
}

static RECT rec_bar_work(RECT *r) {
    MONITORINFO mi = { .cbSize = sizeof(mi) };
    return GetMonitorInfoW(MonitorFromRect(r, MONITOR_DEFAULTTONEAREST), &mi) ? mi.rcWork : g_rec.work;
}

static void rec_layout(void) {
    RECT area = g_rec.region, work = g_rec.work;
    snip_size_t extent = snip_core_record_size(&g_rec.bar, g_rec.scale);
    int w = extent.width, h = extent.height, gap = g_rec.frame_t + px(6);
    int x = area.right - w, y = area.bottom + gap;
    if (y + h > work.bottom) y = area.top - h - gap;
    if (y < work.top) {
        x = work.right - w - px(14);
        y = work.bottom - h - px(14);
    }
    RECT placed;
    if (g_rec.drag.placed && GetWindowRect(g_rec.bar_hwnd, &placed)) {
        work = rec_bar_work(&placed);
        x = placed.left;
        y = placed.top;
    }
    if (g_rec.bar.live && !g_rec.show_toolbar) {
        ShowWindow(g_rec.popup, SW_HIDE);
        ShowWindow(g_rec.bar_hwnd, SW_HIDE);
        return;
    }
    SetWindowPos(g_rec.bar_hwnd, HWND_TOPMOST, fit(x, work.left, work.right, w),
        fit(y, work.top, work.bottom, h), w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    InvalidateRect(g_rec.bar_hwnd, NULL, FALSE);
}

/* The ring is a window region. Tile a small diagonal stripe instead of
 * allocating and clearing a desktop-sized BGRA buffer for each drag. */
static HBRUSH stripe_brush(bool paused) {
    int period = 2 * MAXI(6, px(8));
    uint32_t *pixels;
    HBITMAP tile = win_bitmap(period, period, &pixels);
    if (!tile) return NULL;
    for (int y = 0; y < period; ++y) {
        for (int x = 0; x < period; ++x) {
            bool on = (x + y) % period < period / 2;
            *pixels++ = paused ? (on ? 0xF5A623 : 0x3A3A40) : (on ? 0x1A8CFF : 0xFFFFFF);
        }
    }
    HBRUSH brush = CreatePatternBrush(tile);
    DeleteObject(tile);
    return brush;
}

static void rec_frame(void) {
    HWND hwnd = g_rec.guide_hwnd;
    bool edit = ready();
    int t = g_rec.frame_t = edit ? MAXI(5, px(6)) : MAXI(2, px(3));
    if (!edit && !g_rec.border && !g_rec.panning) {
        ShowWindow(hwnd, SW_HIDE);
        return;
    }
    if (!edit && !(GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_TRANSPARENT)) {
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, GetWindowLongPtrW(hwnd, GWL_EXSTYLE) | WS_EX_TRANSPARENT);
        if (g_rec.stripe) DeleteObject(g_rec.stripe);
        g_rec.stripe = NULL;
    }
    RECT r = g_rec.region, last;
    int w = r.right - r.left + 2 * t, h = r.bottom - r.top + 2 * t;
    GetClientRect(hwnd, &last);
    if (w != last.right || h != last.bottom) {
        HRGN ring = CreateRectRgn(0, 0, w, h);
        HRGN hole = CreateRectRgn(t, t, w - t, h - t);
        bool ok = ring && hole && CombineRgn(ring, ring, hole, RGN_DIFF) != ERROR && SetWindowRgn(hwnd, ring, FALSE);
        if (hole) DeleteObject(hole);
        if (!ok) {
            if (ring) DeleteObject(ring);
            ShowWindow(hwnd, SW_HIDE);
            return;
        }
    }
    SetWindowPos(hwnd, HWND_TOPMOST, r.left - t, r.top - t, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    InvalidateRect(hwnd, NULL, FALSE);
}

void win_record_set_border(bool visible) {
    if (!g_rec.guide_hwnd || g_rec.border == visible) return;
    g_rec.border = visible;
    if (!ready() && !g_rec.bar.finishing) rec_frame();
}

static void rec_select(RECT rect) {
    g_rec.selection = rect;
    snip_record_bar_t *b = &g_rec.bar;
    if (!b->live) g_rec.params.format = b->format == 1 ? REC_FORMAT_GIF : b->format == 2 ? REC_FORMAT_WMV : REC_FORMAT_MP4;
    RECT r = rec_format_region(rect, g_rec.params.format);
    g_rec.region = r;
    b->width = r.right - r.left;
    b->height = r.bottom - r.top;
    InterlockedExchange64(&g_rec.origin, (LONG64)(((ULONGLONG)(DWORD)r.top << 32) | (DWORD)r.left));
    rec_frame();
    if (!g_rec.delay) rec_layout();
    else {
        int side = px(92);
        SetWindowPos(g_rec.popup, HWND_TOPMOST, (r.left + r.right - side) / 2,
            (r.top + r.bottom - side) / 2, side, side, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
}

static void rec_pan_layout(void) {
    RECT r = g_rec.region;
    SetWindowPos(g_rec.pan, g_rec.delay ? HWND_TOPMOST : g_rec.bar_hwnd, r.left, r.top,
        r.right - r.left, r.bottom - r.top, SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

static int frame_edges(HWND hwnd, POINT p) {
    RECT r;
    GetWindowRect(hwnd, &r);
    int corner = g_rec.frame_t + px(18);
    int edges = p.x < r.left + corner ? EDGE_L : p.x >= r.right - corner ? EDGE_R : 0;
    edges |= p.y < r.top + corner ? EDGE_T : p.y >= r.bottom - corner ? EDGE_B : 0;
    int third = (r.right - r.left) / 3;
    return edges == EDGE_T && p.x >= r.left + third && p.x <= r.right - third ? MOVE_FRAME : edges;
}

static void rec_drag(POINT p) {
    RECT r = g_rec.drag_rect, m = g_rec.monitor;
    int dx = p.x - g_rec.drag_point.x, dy = p.y - g_rec.drag_point.y, e = g_rec.edges;
    if (e == MOVE_FRAME) {
        OffsetRect(&r, CLAMPI(dx, m.left - r.left, m.right - r.right), CLAMPI(dy, m.top - r.top, m.bottom - r.bottom));
    } else {
        if (e & EDGE_L) r.left = CLAMPI(r.left + dx, m.left, r.right - 32);
        if (e & EDGE_R) r.right = CLAMPI(r.right + dx, r.left + 32, m.right);
        if (e & EDGE_T) r.top = CLAMPI(r.top + dy, m.top, r.bottom - 32);
        if (e & EDGE_B) r.bottom = CLAMPI(r.bottom + dy, r.top + 32, m.bottom);
    }
    if (!EqualRect(&r, &g_rec.selection)) {
        rec_select(r);
        if (g_rec.panning) rec_pan_layout();
    }
}

static bool can_pan(void) {
    return !g_rec.bar.finishing && !g_rec.dialog && !snip_core_is_capturing() && !win_long_active();
}

/* A hollow guide must let clicks reach the recorded app. Cover the hole
 * only while Alt is held, and keep the grab until the button is released.
 * Non-activating windows cannot rely on the foreground app's key messages. */
static void rec_pan_tick(void) {
    POINT pt;
    bool allowed = can_pan();
    if (g_rec.panning) {
        if (allowed) {
            if (GetAsyncKeyState(VK_LBUTTON) < 0) {
                if (GetCursorPos(&pt)) rec_drag(pt);
                return;
            }
            // Drain a queued release before treating this as lost capture.
            MSG pending;
            if (PeekMessageW(&pending, g_rec.pan, WM_LBUTTONUP, WM_LBUTTONUP, PM_NOREMOVE)) return;
        }
        if (GetCapture() == g_rec.pan) ReleaseCapture();
        g_rec.panning = false;
        g_rec.edges = 0;
    }
    HWND pan = g_rec.pan;
    bool show = allowed && GetAsyncKeyState(VK_MENU) < 0 && !g_rec.edges && !g_rec.drag.active;
    if (show == !!IsWindowVisible(pan)) return;
    if (show) {
        rec_pan_layout();
        if (GetCursorPos(&pt) && WindowFromPoint(pt) == pan) SetCursor(LoadCursorW(NULL, IDC_SIZEALL));
    } else ShowWindow(pan, SW_HIDE);
}

// Under encoder load the live cursor can be ahead of a queued press or release.
static POINT message_point(void) {
    DWORD pos = GetMessagePos();
    return (POINT){ GET_X_LPARAM(pos), GET_Y_LPARAM(pos) };
}

static LRESULT CALLBACK rec_guide_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    POINT p;
    bool pan = hwnd == g_rec.pan;
    switch (msg) {
        case WM_TIMER:
            if (wp == TIMER_PAN) rec_pan_tick();
            return 0;
        case WM_SETCURSOR: {
            if (pan) {
                SetCursor(LoadCursorW(NULL, IDC_SIZEALL));
                return TRUE;
            }
            if (!ready() || !GetCursorPos(&p)) break;
            int e = g_rec.edges ? g_rec.edges : frame_edges(hwnd, p);
            LPCWSTR cursor = e == MOVE_FRAME ? IDC_SIZEALL :
                e == (EDGE_L | EDGE_T) || e == (EDGE_R | EDGE_B) ? IDC_SIZENWSE :
                e == (EDGE_R | EDGE_T) || e == (EDGE_L | EDGE_B) ? IDC_SIZENESW :
                e & (EDGE_L | EDGE_R) ? IDC_SIZEWE : IDC_SIZENS;
            SetCursor(LoadCursorW(NULL, cursor));
            return TRUE;
        }
        case WM_LBUTTONDOWN:
            if (pan ? can_pan() && GetKeyState(VK_MENU) < 0 : ready()) {
                g_rec.drag_point = message_point();
                g_rec.drag_rect = g_rec.selection;
                g_rec.panning = pan;
                g_rec.edges = pan ? MOVE_FRAME : frame_edges(hwnd, g_rec.drag_point);
                SetCapture(hwnd);
            }
            return 0;
        case WM_MOUSEMOVE:
        case WM_LBUTTONUP:
            if (g_rec.edges && (pan ? g_rec.panning && can_pan() : ready())) rec_drag(message_point());
            if (msg == WM_LBUTTONUP && GetCapture() == hwnd) ReleaseCapture();
            return 0;
        case WM_CAPTURECHANGED:
            g_rec.edges = 0;
            g_rec.panning = false;
            if (pan && !ready() && !g_rec.border) ShowWindow(g_rec.guide_hwnd, SW_HIDE);
            return 0;
        case WM_RBUTTONDOWN: return 0;
        case WM_RBUTTONUP:
            if (!pan && ready()) rec_cancel_or_discard();
            return 0;
        case WM_PAINT: {
            if (pan) break;
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            RECT r;
            GetClientRect(hwnd, &r);
            if ((ready() || g_rec.bar.paused) && !g_rec.stripe)
                g_rec.stripe = stripe_brush(g_rec.bar.paused);
            bool striped = ready() || g_rec.bar.paused;
            SetDCBrushColor(dc, g_rec.started ? RGB(229,72,77) : RGB(26,140,255));
            FillRect(dc, &r, striped && g_rec.stripe ? g_rec.stripe : GetStockObject(DC_BRUSH));
            if (ready()) {
                int len = MINI(px(16), MINI(r.right, r.bottom) / 4);
                for (int i = 0; i < 4; ++i) {
                    int x = i & 1 ? r.right - len : 0, y = i & 2 ? r.bottom - len : 0;
                    RECT corner = {x, y, x + len, y + len};
                    FillRect(dc, &corner, GetStockObject(WHITE_BRUSH));
                }
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void popup_font(bool countdown) {
    if (g_rec.font) DeleteObject(g_rec.font);
    g_rec.font = CreateFontW(-px(countdown ? 46 : 12), 0, 0, 0, countdown ? FW_BOLD : FW_NORMAL,
        FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, win_ui_face());
}

static LRESULT CALLBACK rec_popup_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_LBUTTONUP && g_rec.delay) {
        rec_action(SNIP_REC_START);
        return 0;
    }
    if (msg == WM_RBUTTONDOWN) return 0;
    if (msg == WM_RBUTTONUP) {
        rec_cancel_or_discard();
        return 0;
    }
    if (msg == WM_PAINT) {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(hwnd, &ps);
        RECT r;
        GetClientRect(hwnd, &r);
        bool dark = snip_core_is_dark_theme();
        bool cd = g_rec.delay != 0;
        SetDCBrushColor(dc, cd ? RGB(26,140,255) : dark ? 0x5A5A5A : 0x8C8C8C);
        FillRect(dc, &r, GetStockObject(DC_BRUSH));
        int t = cd ? MAXI(1, px(2)) : 1;
        InflateRect(&r, -t, -t);
        SetDCBrushColor(dc, dark ? 0x2B2B2B : cd ? 0xF7F7F7 : 0xFFFFFF);
        FillRect(dc, &r, GetStockObject(DC_BRUSH));
        uint32_t bg = dark ? 0x2B2B2B : cd ? 0xF7F7F7 : 0xFFFFFF;
        /* GDI ClearType fringes against an unknown background on layered
         * windows. Rasterize against this panel color and blit, like the
         * preferences text path (issue #140 follow-up). */
        char utf8[512];
        const char *text = NULL;
        size_t len = 0;
        if (cd) {
            utf8[0] = (char)('0' + CLAMPI(g_rec.remaining, 1, 9));
            utf8[1] = 0;
            text = utf8;
            len = 1;
        } else if (g_rec.text[0]) {
            len = (size_t)win_utf8(g_rec.text, utf8, ARRAYSIZE(utf8)) - 1;
            text = utf8;
        }
        if (text && len) {
            snip_font_t font = { .pixel_size = (float)(cd ? px(46) : px(12)), .bold = cd };
            snip_size_t size = win_text_measure(NULL, &font, text, len);
            int tw = MINI((int)size.width, r.right - r.left);
            int th = MINI((int)size.height, r.bottom - r.top);
            size_t needed = (size_t)tw * (size_t)th * 4;
            if (needed > g_rec.tip_capacity) {
                free(g_rec.tip_pixels);
                g_rec.tip_pixels = malloc(needed);
                g_rec.tip_capacity = g_rec.tip_pixels ? needed : 0;
            }
            if (g_rec.tip_pixels && tw > 0 && th > 0 && win_text_rasterize_bgra(NULL, &font, text, len,
                    bg, dark ? 0xF0F0F0 : 0x1F1F1F, (uint8_t *)g_rec.tip_pixels, tw, th, tw * 4)) {
                BITMAPINFO bi = {0};
                bi.bmiHeader = (BITMAPINFOHEADER){sizeof(BITMAPINFOHEADER), tw, -th, 1, 32, BI_RGB, 0, 0, 0, 0, 0};
                SetDIBitsToDevice(dc, (r.left + r.right - tw) / 2, (r.top + r.bottom - th) / 2,
                    tw, th, 0, 0, 0, th, g_rec.tip_pixels, &bi, DIB_RGB_COLORS);
            }
        }
        EndPaint(hwnd, &ps);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void rec_tip(void) {
    if (!g_rec.popup || g_rec.delay) return;
    if (g_rec.bar.live && !g_rec.show_toolbar) {
        ShowWindow(g_rec.popup, SW_HIDE);
        return;
    }
    int center;
    UINT hover = g_rec.bar.hover;
    bool bound = hover <= SNIP_REC_STOP && (g_rec.shortcuts & (1u << hover));
    const char *text = snip_core_record_hint(&g_rec.bar, g_rec.scale, bound, &center);
    if (!text || !win_wide(text, g_rec.text, 160)) {
        ShowWindow(g_rec.popup, SW_HIDE);
        return;
    }
    RECT r;
    GetWindowRect(g_rec.bar_hwnd, &r);
    RECT work = rec_bar_work(&r);
    HDC dc = GetDC(g_rec.popup);
    HGDIOBJ old = SelectObject(dc, g_rec.font);
    SIZE size = {0};
    GetTextExtentPoint32W(dc, g_rec.text, lstrlenW(g_rec.text), &size);
    SelectObject(dc, old);
    ReleaseDC(g_rec.popup, dc);
    int w = size.cx + px(14), h = px(24);
    int x = fit(r.left + center - w / 2, work.left, work.right, w);
    int y = r.bottom + px(4);
    if (y + h > work.bottom - px(4)) y = r.top - h - px(4);
    SetWindowPos(g_rec.popup, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    InvalidateRect(g_rec.popup, NULL, FALSE);
}

static const WCHAR *rec_ext(void) {
    return g_rec.bar.format == 1 ? L"gif" : g_rec.bar.format == 2 ? L"wmv" : L"mp4";
}

static bool record_publish(void);
static bool record_size(uint64_t *bytes);

static DWORD WINAPI record_worker(void *unused) {
    (void)unused;
    HRESULT close_hr = S_OK;
    HRESULT hr = rec_session_run(&g_rec.params, g_rec.stop, g_rec.pause, g_rec.changed,
                                 0, g_rec.bar_hwnd, &g_rec.output, NULL, &close_hr);
    g_rec.result = hr == S_OK ? close_hr : hr;
    /* The UI publishes its one-time discard decision before signalling stop.
     * A failed or unsignalled worker must not read it or edit the file. */
    if (g_rec.result == S_OK && WaitForSingleObject(g_rec.stop, 0) == WAIT_OBJECT_0 && !g_rec.discard && !g_rec.copy_mode) {
        if (g_rec.output.tag_hd_mp4) rec_tag_mp4(g_rec.params.path);
        // Publishing to another volume can block on a full file copy.
        uint64_t bytes;
        if (record_size(&bytes) && bytes) g_rec.published = record_publish();
    }
    // Publish the result before posting. The UI can release the session
    // as soon as it sees complete, even while this thread is returning.
    HWND bar = g_rec.bar_hwnd;
    InterlockedExchange(&g_rec.complete, 1);
    PostMessageW(bar, REC_WM_DONE, 0, 0);
    return 0;
}

static bool create_record_temp(const WCHAR *folder, int n, DWORD access) {
    RecParams *p = &g_rec.params;
    if (n <= 0 || n > MAX_PATH - 39) return false;
    memcpy(p->path, folder, n * sizeof(WCHAR));
    wsprintfW(p->path + n, L"sniplite-%08x-%08x.part.%s", GetCurrentProcessId(), GetTickCount(), rec_ext());
    DWORD share = access & DELETE ? FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE : 0;
    HANDLE file = CreateFileW(p->path, access, share, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return false;
    if (share) {
        // A drop folder can grant DELETE on creation but deny it on reopen.
        // Verify the encoder and rename can reopen before writing any frames.
        HANDLE probe = CreateFileW(p->path, GENERIC_READ | GENERIC_WRITE | DELETE,
                                   share, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (probe == INVALID_HANDLE_VALUE) {
            FILE_DISPOSITION_INFO info = { TRUE };
            SetFileInformationByHandle(file, FileDispositionInfo, &info, sizeof(info));
            CloseHandle(file);
            return false;
        }
        CloseHandle(probe);
    }
    CloseHandle(file);
    return true;
}

/* Remove copied files left from a previous copy-to-clipboard session. They
 * live in the system temp dir under the sniplite-rec-<timestamp> name, which
 * never collides with normally published recordings (sniplite-<pid>-<tick>). */
static void rec_clean_copied(void) {
    WCHAR folder[MAX_PATH];
    DWORD len = GetTempPathW(MAX_PATH, folder);
    if (!len || len >= MAX_PATH) return;
    WCHAR pattern[MAX_PATH];
    if (wsprintfW(pattern, L"%ssniplite-rec-*.*", folder) >= MAX_PATH) return;
    WIN32_FIND_DATAW fd;
    HANDLE find = FindFirstFileW(pattern, &fd);
    if (find == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        WCHAR full[MAX_PATH];
        if (wsprintfW(full, L"%s%s", folder, fd.cFileName) < MAX_PATH) DeleteFileW(full);
    } while (FindNextFileW(find, &fd));
    FindClose(find);
}

/* Keep the encoder on a local disk. When the output is on another fixed
 * drive, write beside it and finish with a rename instead of a full copy.
 * Missing, long, remote or unwritable folders retain the system temp path. */
static bool record_temp(void) {
    rec_clean_copied();
    WCHAR folder[MAX_PATH];
    DWORD len = GetTempPathW(MAX_PATH, folder);
    const WCHAR *dst = g_rec.destination;
    if (g_rec.folder_len >= 3 && dst[1] == L':' && (dst[2] == L'\\' || dst[2] == L'/') &&
        (!len || len >= MAX_PATH || CompareStringOrdinal(dst, 2, folder, 2, TRUE) != CSTR_EQUAL)) {
        WCHAR root[] = { dst[0], L':', L'\\', 0 };
        if (GetDriveTypeW(root) == DRIVE_FIXED &&
            create_record_temp(dst, g_rec.folder_len, GENERIC_WRITE | DELETE)) return true;
    }
    return len < MAX_PATH && create_record_temp(folder, (int)len, GENERIC_WRITE);
}

static bool record_begin(void) {
    RecParams *p = &g_rec.params;
    snip_record_bar_t *b = &g_rec.bar;
    p->region = g_rec.region;
    p->origin = &g_rec.origin;
    if (!record_temp()) return false;

    win_record_shortcuts(false);
    ShowWindow(g_rec.popup, SW_HIDE);
    if (g_rec.delay) {
        popup_font(false);
        SetLayeredWindowAttributes(g_rec.popup, 0, 255, LWA_ALPHA);
    }
    snip_core_record_remember(b);
    p->options.fps = b->fps;
    p->audio = b->format == 0 ? b->audio : 0;
    b->audio = p->audio;
    p->click_fx = b->clicks;
    p->cursor = &g_rec.cursor;
    p->mute = &g_rec.mute;
    g_rec.cursor = b->cursor;
    b->live = true;
    win_record_shortcuts(true);
    b->hover = 0;
    g_rec.delay = 0;
    rec_frame();
    rec_layout();

    g_rec.stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    g_rec.pause = CreateEventW(NULL, TRUE, FALSE, NULL);
    g_rec.changed = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (g_rec.stop && g_rec.pause && g_rec.changed)
        g_rec.worker = CreateThread(NULL, 0, record_worker, NULL, 0, NULL);
    if (g_rec.worker) return true;
    DeleteFileW(p->path);
    return false;
}

static void rec_finish(bool discard) {
    if (!g_rec.worker || g_rec.bar.finishing) return;
    g_rec.discard = discard;
    g_rec.bar.finishing = true;
    SetEvent(g_rec.stop);
    win_record_shortcuts(false);
    ShowWindow(g_rec.popup, SW_HIDE);
    ShowWindow(g_rec.guide_hwnd, SW_HIDE);
    if (discard || !g_rec.started) ShowWindow(g_rec.bar_hwnd, SW_HIDE);
    SetEvent(g_rec.changed);
    InvalidateRect(g_rec.bar_hwnd, NULL, FALSE);
}

static bool record_size(uint64_t *bytes) {
    WIN32_FILE_ATTRIBUTE_DATA attr;
    if (!GetFileAttributesExW(g_rec.params.path, GetFileExInfoStandard, &attr)) return false;
    *bytes = ((uint64_t)attr.nFileSizeHigh << 32) | attr.nFileSizeLow;
    return true;
}

/* Put the finished recording on the clipboard as a file (CF_HDROP) instead of
 * publishing it to the save folder. The temp file is renamed to a friendly
 * name in the system temp dir; the next recording cleans such leftovers. */
static bool clipboard_files(HWND owner, const WCHAR *path) {
    size_t len = wcslen(path);
    size_t bytes = sizeof(DROPFILES) + (len + 2) * sizeof(WCHAR);
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (!mem) return false;
    DROPFILES *df = (DROPFILES *)GlobalLock(mem);
    if (!df) {
        GlobalFree(mem);
        return false;
    }
    df->pFiles = sizeof(DROPFILES);
    df->fWide = TRUE;
    WCHAR *files = (WCHAR *)((uint8_t *)df + sizeof(DROPFILES));
    wcscpy(files, path);
    files[len + 1] = 0;
    GlobalUnlock(mem);
    if (!OpenClipboard(owner)) {
        GlobalFree(mem);
        return false;
    }
    EmptyClipboard();
    HGLOBAL set = SetClipboardData(CF_HDROP, mem);
    CloseClipboard();
    if (!set) GlobalFree(mem);
    return set != NULL;
}

static bool rec_rename_copied(WCHAR *out, size_t out_chars) {
    WCHAR folder[MAX_PATH];
    DWORD len = GetTempPathW(MAX_PATH, folder);
    if (!len || len >= MAX_PATH) return false;
    SYSTEMTIME t;
    GetLocalTime(&t);
    WCHAR name[MAX_PATH];
    if (wsprintfW(name, L"sniplite-rec-%04d%02d%02d-%02d%02d%02d.%s",
                  t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, rec_ext()) >= MAX_PATH)
        return false;
    if ((size_t)len + wcslen(name) + 1 > out_chars) return false;
    wsprintfW(out, L"%s%s", folder, name);
    // The part file may sit on the save drive; MOVEFILE_COPY_ALLOWED covers both.
    if (!MoveFileExW(g_rec.params.path, out, MOVEFILE_COPY_ALLOWED | MOVEFILE_WRITE_THROUGH))
        return false;
    return true;
}

static void rec_copy(void) {
    if (!g_rec.worker || g_rec.bar.finishing) return;
    g_rec.copy_mode = true;
    rec_finish(false);
}

/* Another screenshot can change the active app while the recorder is open.
 * Keep the original folder, title and timestamp, just as in 1.x. */
static void record_destination(void) {
    WCHAR stem[MAX_PATH];
    WCHAR *path = g_rec.destination;
    int n = win_capture_folder(path, snip_core_output_dir(true));
    if (n && win_capture_stem(stem) && n + lstrlenW(stem) + 12 < MAX_PATH) {
        g_rec.folder_len = n;
        lstrcpyW(path + n, stem);
    } else
        path[0] = 0;
}

/* Move only after the encoder closes. Never overwrite a file created while
 * recording or fall back to deleting a recording on a failed save. */
static bool record_publish(void) {
    WCHAR *path = g_rec.destination;
    int n = lstrlenW(path);
    if (!n) return false;
    for (int i = 0; i < 1000; ++i) {
        if (i) wsprintfW(path + n, L"_%d.%s", i, rec_ext());
        else wsprintfW(path + n, L".%s", rec_ext());
        if (MoveFileExW(g_rec.params.path, path, MOVEFILE_COPY_ALLOWED | MOVEFILE_WRITE_THROUGH)) return true;
        DWORD error = GetLastError();
        if (!win_name_taken(path, error)) break;
    }
    return false;
}

/* Report what the encoder actually received, including device loss after
 * the last toolbar update. The worker no longer touches the session. */
static void record_notice(const WCHAR *path, bool quitting) {
    const RecOutput *out = &g_rec.output;
    win_label_t title;
    win_label(title, WL_RECORDING_SAVED);
    if (out->requested_audio == out->active_audio) {
        if (!quitting) win_notice_recorded(title, path, &g_rec.work, false);
        return;
    }
    static const uint16_t sources[REC_AUD_COUNT] = {WL_OFF, WL_SYSTEM, WL_MIC, WL_BOTH};
    unsigned pattern = out->lost_audio ? WL_S_PARTIAL_AUDIO_S : WL_S_AUDIO_S;
    int source = out->lost_audio ? out->lost_audio : out->active_audio;
    win_label_t format, audio;
    WCHAR summary[256];
    wsprintfW(summary, win_label(format, pattern), title, win_label(audio, sources[source]));
    // The toast timer no longer runs after the main message loop exits.
    if (quitting) MessageBoxW(NULL, path, summary, MB_ICONWARNING | MB_SETFOREGROUND | MB_TOPMOST);
    else win_notice_recorded(summary, path, &g_rec.work, true);
}

/* The recording controls are hidden and the recorded app can still own
 * the foreground. Keep recovery paths visible until acknowledged. */
static void record_error(unsigned message, const WCHAR *path) {
    win_label_t text;
    const WCHAR *label = win_label(text, message);
    MessageBoxW(NULL, path ? path : label, path ? label : L"sniplite",
                MB_SETFOREGROUND | MB_TOPMOST | (path ? MB_ICONWARNING : MB_ICONERROR));
}

static void record_save(bool quitting) {
    g_rec.dialog = true;
    win_record_shortcuts(false);
    KillTimer(g_rec.bar_hwnd, TIMER_RECORD);
    ShowWindow(g_rec.popup, SW_HIDE);
    ShowWindow(g_rec.pan, SW_HIDE);
    ShowWindow(g_rec.guide_hwnd, SW_HIDE);
    ShowWindow(g_rec.bar_hwnd, SW_HIDE);
    if (g_rec.copy_mode && !g_rec.copy_done) {
        // Copy-to-clipboard: rename the temp file to a friendly name and put
        // the file itself on the clipboard; never publish to the save folder.
        g_rec.copy_done = true;
        WCHAR final_path[MAX_PATH];
        win_label_t notice;
        if (rec_rename_copied(final_path, COUNTOF(final_path)) &&
            clipboard_files(g_rec.bar_hwnd, final_path)) {
            win_notice(win_label(notice, WL_COPIED), 1400);
        } else {
            record_error(WL_COPY_FAILED, NULL);
        }
        win_rec_cleanup();
        return;
    }
    const WCHAR *temp = g_rec.params.path;
    if (g_rec.published) {
        record_notice(g_rec.destination, quitting);
    } else if (g_rec.discard || g_rec.result == S_FALSE) {
        if (!DeleteFileW(temp)) {
            DWORD error = GetLastError();
            if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND)
                record_error(WL_COULD_NOT_DELETE_TEMPORARY_FILE, temp);
        }
    } else {
        uint64_t bytes;
        bool exists = record_size(&bytes);
        DWORD error = exists ? ERROR_SUCCESS : GetLastError();
        if ((exists && !bytes) || error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) {
            if (exists) DeleteFileW(temp);
            record_error(WL_RECORDING_FAILED_CHECK_THE_ENCODER_OR_CHOOSE_ANOTHER_FORMAT, NULL);
        } else {
            unsigned msg = FAILED(g_rec.result) ? WL_RECORDING_FAILED_TEMPORARY_FILE_RETAINED : WL_SAVE_FAILED_TEMPORARY_FILE_RETAINED;
            record_error(msg, temp);
        }
    }
    win_rec_cleanup();
}

int win_record_state(void) {
    if (!g_rec.bar_hwnd) return 0;
    if (!g_rec.started || g_rec.bar.finishing || g_rec.dialog) return -1;
    return g_rec.bar.paused ? 2 : 1;
}

void win_record_command(bool stop) {
    if (win_record_state() > 0) rec_action(stop ? SNIP_REC_STOP : SNIP_REC_PAUSE);
}

static void rec_pause(void) {
    if (g_rec.bar.paused) {
        g_rec.paused_at = GetTickCount64();
        SetEvent(g_rec.pause);
    } else {
        g_rec.start += GetTickCount64() - g_rec.paused_at;
        ResetEvent(g_rec.pause);
    }
    SetEvent(g_rec.changed);
    if (g_rec.guide_hwnd) InvalidateRect(g_rec.guide_hwnd, NULL, FALSE);
    InvalidateRect(g_rec.bar_hwnd, NULL, FALSE);
    rec_tip();
}

void win_record_shutdown(void) {
    if (!g_rec.bar_hwnd || g_rec.dialog) return;
    if (g_rec.worker) {
        rec_finish(false);
        WaitForSingleObject(g_rec.worker, INFINITE);
        record_save(true);
    } else win_rec_cleanup();
}

/* Right-click cancels setup/countdown or discards an active recording,
 * mirroring the screenshot overlay's right-click cancel. */
static void rec_cancel_or_discard(void) {
    if (g_rec.dialog || g_rec.bar.finishing) return;
    if (g_rec.bar.live) rec_finish(true);
    else rec_action(SNIP_REC_CANCEL);
}

static void rec_action(int id) {
    snip_record_bar_t *b = &g_rec.bar;
    if (g_rec.dialog || (id == SNIP_REC_PAUSE && !g_rec.started)) return;
    if (!snip_core_record_action(b, id, g_rec.delay != 0)) return;
    switch (id) {
        case SNIP_REC_FORMAT:
            rec_select(g_rec.selection);
            break;
        case SNIP_REC_CURSOR:
            InterlockedExchange(&g_rec.cursor, b->cursor);
            break;
        case SNIP_REC_MUTE:
            InterlockedExchange(&g_rec.mute, b->muted);
            SetEvent(g_rec.changed);
            break;
        case SNIP_REC_START:
            if (g_rec.edges) ReleaseCapture();
            if (!g_rec.delay && !SetTimer(g_rec.bar_hwnd, TIMER_RECORD, 100, NULL)) {
                win_rec_cleanup();
                record_error(WL_RECORDING_FAILED_CHECK_THE_ENCODER_OR_CHOOSE_ANOTHER_FORMAT, NULL);
                return;
            }
            if (b->countdown && !g_rec.delay) {
                g_rec.remaining = b->countdown;
                g_rec.delay = GetTickCount64() + b->countdown * 1000;
                ShowWindow(g_rec.bar_hwnd, SW_HIDE);
                popup_font(true);
                SetLayeredWindowAttributes(g_rec.popup, 0, 232, LWA_ALPHA);
                rec_select(g_rec.selection);
                InvalidateRect(g_rec.popup, NULL, FALSE);
            } else if (!record_begin()) {
                win_rec_cleanup();
                record_error(WL_CANNOT_CREATE_RECORDING_FILE, NULL);
            }
            return;
        case SNIP_REC_CANCEL: win_rec_cleanup(); return;
        case SNIP_REC_PAUSE: rec_pause(); return;
        case SNIP_REC_DISCARD: rec_finish(true); return;
        case SNIP_REC_STOP: rec_finish(false); return;
        case SNIP_REC_COPY: rec_copy(); return;
    }
    InvalidateRect(g_rec.bar_hwnd, NULL, FALSE);
    rec_tip();
}

static void rec_tick(void) {
    snip_record_bar_t *b = &g_rec.bar;
    ULONGLONG now = GetTickCount64();
    if (g_rec.delay) {
        int count = now >= g_rec.delay ? 0 : (int)((g_rec.delay - now + 999) / 1000);
        if (!count) rec_action(SNIP_REC_START);
        else if (count != g_rec.remaining) {
            g_rec.remaining = count;
            InvalidateRect(g_rec.popup, NULL, FALSE);
        }
    } else if (g_rec.worker && WaitForSingleObject(g_rec.worker, 0) == WAIT_OBJECT_0) {
        record_save(false);
    } else if (g_rec.started && !b->paused && !b->finishing) {
        ULONGLONG elapsed = now - g_rec.start;
        bool dim = elapsed % 1000 >= 500;
        int sec = (int)(elapsed / 1000);
        if (b->seconds != sec || b->dim_dot != dim) {
            if (b->seconds != sec) record_size(&b->file_bytes);
            b->seconds = sec;
            b->dim_dot = dim;
            InvalidateRect(g_rec.bar_hwnd, NULL, FALSE);
        }
    }
}

static void rec_hover(HWND hwnd, int id) {
    if (g_rec.bar.hover == id) return;
    g_rec.bar.hover = id;
    if (id) {
        TRACKMOUSEEVENT tracking = {sizeof(tracking), TME_LEAVE, hwnd, 0};
        TrackMouseEvent(&tracking);
    }
    rec_tip();
    InvalidateRect(hwnd, NULL, FALSE);
}

static LRESULT CALLBACK rec_bar_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    snip_record_bar_t *b = &g_rec.bar;
    if (win_bar_drag(hwnd, msg, wp, lp, &g_rec.drag)) {
        rec_hover(hwnd, 0);
        return TRUE;
    }
    switch (msg) {
        case WM_SETCURSOR: {
            POINT pt;
            if (LOWORD(lp) != HTCLIENT || !GetCursorPos(&pt) || !ScreenToClient(hwnd, &pt)) break;
            int id = snip_core_record_bar(b, g_rec.scale, pt.x, pt.y, NULL);
            SetCursor(LoadCursorW(NULL, id ? IDC_ARROW : IDC_SIZEALL));
            return TRUE;
        }
        case REC_WM_DONE:
            if (!g_rec.dialog && g_rec.worker && InterlockedCompareExchange(&g_rec.complete, 0, 0))
                record_save(false);
            return 0;
        case REC_WM_STARTED:
        case REC_WM_AUDIO_LOST:
            if (b->finishing || g_rec.dialog) return 0;
            if (msg == REC_WM_STARTED) {
                g_rec.started = true;
                g_rec.start = (ULONGLONG)lp;
                if (g_rec.guide_hwnd) InvalidateRect(g_rec.guide_hwnd, NULL, FALSE);
                b->audio = (int)wp;
                b->missing_audio = g_rec.params.audio & ~b->audio;
            } else {
                b->audio = (int)lp;
                b->missing_audio = (int)wp;
                b->audio_lost = true;
            }
            rec_hover(hwnd, 0);
            rec_layout();
            return 0;
        case WM_TIMER:
            if (!g_rec.dialog && wp == TIMER_RECORD) rec_tick();
            return 0;
        case WM_HOTKEY:
            if (wp <= SNIP_REC_STOP && (g_rec.shortcuts & (1u << wp))) rec_action((int)wp);
            return 0;
        case WM_RBUTTONDOWN: return 0;
        case WM_RBUTTONUP:
            rec_cancel_or_discard();
            return 0;
        case WM_MOUSEMOVE:
        case WM_LBUTTONDOWN:
        case WM_LBUTTONUP: {
            int id = snip_core_record_bar(b, g_rec.scale, GET_X_LPARAM(lp), GET_Y_LPARAM(lp), NULL);
            if (id == SNIP_REC_PAUSE && !g_rec.started) {
                rec_hover(hwnd, 0);
                if (msg != WM_LBUTTONUP) return 0;
            } else rec_hover(hwnd, id);
            if (msg == WM_LBUTTONDOWN) {
                if (!id) SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, GetMessagePos());
                else {
                    b->pressed = id;
                    SetCapture(hwnd);
                    InvalidateRect(hwnd, NULL, FALSE);
                }
            } else if (msg == WM_LBUTTONUP) {
                int pressed = b->pressed;
                if (GetCapture() == hwnd) ReleaseCapture();
                if (id && id == pressed) rec_action(id);
            }
            return 0;
        }
        case WM_EXITSIZEMOVE: {
            RECT r;
            GetWindowRect(hwnd, &r);
            RECT work = rec_bar_work(&r);
            SetWindowPos(hwnd, NULL, fit(r.left, work.left, work.right, r.right - r.left),
                fit(r.top, work.top, work.bottom, r.bottom - r.top), 0, 0, SWP_NOZORDER | SWP_NOSIZE | SWP_NOACTIVATE);
            return 0;
        }
        case WM_CAPTURECHANGED:
            b->pressed = 0;
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_MOUSELEAVE: rec_hover(hwnd, 0); return 0;
        case WM_CLOSE: rec_action(b->live ? SNIP_REC_STOP : SNIP_REC_CANCEL); return 0;
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            snip_size_t extent = snip_core_record_size(b, g_rec.scale);
            int w = extent.width, h = extent.height;
            size_t size = (size_t)w * h * 4;
            if (size > g_rec.capacity) {
                uint32_t *pixels = realloc(g_rec.pixels, size);
                if (pixels) {
                    g_rec.pixels = pixels;
                    g_rec.capacity = size;
                }
            }
            if (size && size <= g_rec.capacity) {
                snip_core_record_bar(b, g_rec.scale, 0, 0, g_rec.pixels);
                BITMAPINFO bi = {0};
                bi.bmiHeader = (BITMAPINFOHEADER){sizeof(BITMAPINFOHEADER), w, -h, 1, 32, BI_RGB, 0, 0, 0, 0, 0};
                SetDIBitsToDevice(dc, 0, 0, w, h, 0, 0, 0, h, g_rec.pixels, &bi, DIB_RGB_COLORS);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

void win_record_start(void *ctx, int32_t display_index, snip_rect_t region, bool as_gif) {
    win_context_t *win = ctx;
    if (!win || g_rec.bar_hwnd || display_index < 0 || display_index >= win->captured_count) return;
    win_display_slot_t *slot = &win->slots[display_index];
    RECT area = {region.left, region.top, region.right, region.bottom};
    OffsetRect(&area, slot->monitor_rect.left, slot->monitor_rect.top);
    if (area.right - area.left < 16 || area.bottom - area.top < 16) return;
    snip_settings_t prefs = snip_core_settings();
    MONITORINFO info = { .cbSize = sizeof(info) };
    if (!GetMonitorInfoW(MonitorFromRect(&area, MONITOR_DEFAULTTONEAREST), &info)) return;
    record_destination();
    g_rec.monitor = info.rcMonitor;
    g_rec.work = info.rcWork;
    g_rec.scale = slot->scale_factor;
    g_rec.border = prefs.rec_border;
    g_rec.show_toolbar = prefs.rec_toolbar;
    g_rec.params.options = (RecOptions){prefs.fps, prefs.rec_quality, prefs.rec_kbps};
    snip_core_record_init(&g_rec.bar, as_gif);

    static bool registered;
    if (!registered) {
        WNDCLASSEXW wc = { .cbSize=sizeof(wc), .hInstance=win->instance,
            .hCursor=LoadCursorW(NULL, IDC_ARROW), .lpfnWndProc=rec_guide_proc,
            .lpszClassName=L"sniplite_next.rec_guide" };
        RegisterClassExW(&wc);
        wc.lpszClassName = L"sniplite_next.rec_pan";
        wc.hbrBackground = GetStockObject(BLACK_BRUSH);
        RegisterClassExW(&wc);
        wc.hbrBackground = NULL;
        wc.lpfnWndProc = rec_bar_proc;
        wc.lpszClassName = L"sniplite_next.rec_bar";
        RegisterClassExW(&wc);
        wc.lpfnWndProc = rec_popup_proc;
        wc.lpszClassName = L"sniplite_next.rec_popup";
        RegisterClassExW(&wc);
        registered = true;
    }
    DWORD ex = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
    g_rec.guide_hwnd = CreateWindowExW(ex | WS_EX_LAYERED, L"sniplite_next.rec_guide", L"", WS_POPUP,
        0, 0, 1, 1, NULL, NULL, win->instance, NULL);
    g_rec.pan = CreateWindowExW(ex | WS_EX_LAYERED, L"sniplite_next.rec_pan", L"", WS_POPUP,
        0, 0, 1, 1, NULL, NULL, win->instance, NULL);
    g_rec.bar_hwnd = CreateWindowExW(ex, L"sniplite_next.rec_bar", L"", WS_POPUP,
        0, 0, 1, 1, NULL, NULL, win->instance, NULL);
    g_rec.popup = CreateWindowExW(ex | WS_EX_LAYERED, L"sniplite_next.rec_popup", L"", WS_POPUP,
        0, 0, 1, 1, NULL, NULL, win->instance, NULL);
    if (!g_rec.guide_hwnd || !g_rec.bar_hwnd || !g_rec.popup) {
        win_rec_cleanup();
        return;
    }
    popup_font(false);
    SetLayeredWindowAttributes(g_rec.guide_hwnd, 0, 255, LWA_ALPHA);
    SetLayeredWindowAttributes(g_rec.popup, 0, 255, LWA_ALPHA);
    /* Do not mark the recording controls WDA_EXCLUDEFROMCAPTURE: DXGI
     * Desktop Duplication renders such windows as opaque black rectangles
     * on Windows 10 (issue #140). The toolbar is either captured as shown
     * or hidden for the whole recording by rec_toolbar. */
    if (g_rec.pan && SetLayeredWindowAttributes(g_rec.pan, 0, 1, LWA_ALPHA))
        SetTimer(g_rec.pan, TIMER_PAN, 16, NULL);
    win_record_shortcuts(true);
    rec_select(area);
}

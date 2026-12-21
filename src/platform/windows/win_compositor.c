/*
 * win_compositor.c
 *
 * Per-monitor borderless Win32 overlays and retained-layer backbuffer composition.
 */

#include "win_platform.h"
#include "win_labels.h"
#include "dialog.h"
#include <assert.h>
#include <commdlg.h>
#include <dwmapi.h>
#include <imm.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <uxtheme.h>
#include <windowsx.h>

static HWND capture_windows[SNIP_MAX_DISPLAYS];
static HWND gpu_windows[SNIP_MAX_DISPLAYS];
static UINT taskbar_created;
#define DISPLAY_TIMER 146
static bool dialog_open;

/* Encode (display_index, layer_kind) into an opaque handle. */
static inline snip_layer_handle_t encode_handle(int32_t display_index, snip_layer_kind_t kind) {
    return ((uint64_t)(display_index + 1) << 16) | (uint64_t)kind;
}

/* Read active Windows keyboard modifier bitmask. */
static uint32_t pointer_modifiers(void) {
    uint32_t m = SNIP_MOD_NONE;
    if (GetKeyState(VK_SHIFT) & 0x8000) m |= SNIP_MOD_SHIFT;
    if (GetKeyState(VK_CONTROL) & 0x8000) m |= SNIP_MOD_CTRL;
    if (GetKeyState(VK_MENU) & 0x8000) m |= SNIP_MOD_ALT;
    return m;
}

uint32_t win_modifiers(void) {
    uint32_t m = pointer_modifiers();
    if ((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) m |= SNIP_MOD_SUPER;
    return m;
}

/* Translate Win32 VK_* code into normalized snip_key_code_t. */
static snip_key_code_t translate_vk(WPARAM vk) {
    switch (vk) {
        case VK_ESCAPE: return SNIP_KEY_ESCAPE;
        case VK_RETURN: return SNIP_KEY_ENTER;
        case VK_BACK: return SNIP_KEY_BACKSPACE;
        case VK_DELETE: return SNIP_KEY_DELETE;
        case VK_TAB: return SNIP_KEY_TAB;
        case VK_LEFT: return SNIP_KEY_LEFT;
        case VK_RIGHT: return SNIP_KEY_RIGHT;
        case VK_UP: return SNIP_KEY_UP;
        case VK_DOWN: return SNIP_KEY_DOWN;
        case 'A': return SNIP_KEY_A;
        case 'C': return SNIP_KEY_C;
        case 'D': return SNIP_KEY_D;
        case 'G': return SNIP_KEY_G;
        case 'L': return SNIP_KEY_L;
        case 'O': return SNIP_KEY_O;
        case 'R': return SNIP_KEY_R;
        case 'S': return SNIP_KEY_S;
        case 'T': return SNIP_KEY_T;
        case 'W': return SNIP_KEY_W;
        case 'Y': return SNIP_KEY_Y;
        case 'Z': return SNIP_KEY_Z;
        case '1': return SNIP_KEY_1;
        case '2': return SNIP_KEY_2;
        case '3': return SNIP_KEY_3;
        case '4': return SNIP_KEY_4;
        case '5': return SNIP_KEY_5;
        case '6': return SNIP_KEY_6;
        case '7': return SNIP_KEY_7;
        case '8': return SNIP_KEY_8;
        case '9': return SNIP_KEY_9;
        default: return SNIP_KEY_UNKNOWN;
    }
}

static inline snip_rect_t intersect_rect(snip_rect_t a, snip_rect_t b) {
    return (snip_rect_t){ max(a.left, b.left), max(a.top, b.top),
                          min(a.right, b.right), min(a.bottom, b.bottom) };
}

static inline snip_rect_t union_rect(snip_rect_t a, snip_rect_t b) {
    return (snip_rect_t){ min(a.left, b.left), min(a.top, b.top),
                          max(a.right, b.right), max(a.bottom, b.bottom) };
}

static inline bool empty_rect(snip_rect_t r) {
    return r.left >= r.right || r.top >= r.bottom;
}

static inline int64_t rect_area(snip_rect_t r) {
    return (int64_t)(r.right - r.left) * (r.bottom - r.top);
}

/* A moving solid rectangle can expose at most four non-overlapping strips. */
typedef struct {
    snip_rect_t bounds;
    snip_rect_t rects[SNIP_LAYER_COUNT * 4 + 2 + ARRAYSIZE(((win_display_slot_t *)0)->patches)];
    int32_t count;
} damage_t;

/* Merge neighboring strips only when the extra pixels cost less than a tiny blit. */
static void add_damage(damage_t *damage, snip_rect_t rect) {
    rect = intersect_rect(rect, damage->bounds);
    if (empty_rect(rect)) return;
    for (int32_t i = 0; i < damage->count;) {
        snip_rect_t prev = damage->rects[i];
        snip_rect_t merged = union_rect(prev, rect);
        if (rect_area(merged) <= rect_area(prev) + rect_area(rect) + 512) {
            rect = merged;
            damage->rects[i] = damage->rects[--damage->count];
        } else {
            i++;
        }
    }
    assert(damage->count < (int32_t)ARRAYSIZE(damage->rects));
    damage->rects[damage->count++] = rect;
}

/* Exclude the unchanged interior when the dim mask or a frame edge moves. */
static void add_strips(damage_t *damage, snip_rect_t outer, snip_rect_t inner) {
    add_damage(damage, (snip_rect_t){ outer.left, outer.top, outer.right, inner.top });
    add_damage(damage, (snip_rect_t){ outer.left, inner.bottom, outer.right, outer.bottom });
    add_damage(damage, (snip_rect_t){ outer.left, inner.top, inner.left, inner.bottom });
    add_damage(damage, (snip_rect_t){ inner.right, inner.top, outer.right, inner.bottom });
}

/* Collect changed pixels from old and new retained layer bounds. */
static void collect_damage(damage_t *damage, win_layer_t *layer) {
    snip_rect_t old = layer->prev_frame;
    snip_rect_t now = layer->frame;
    if (layer->prev_visible && layer->visible && !layer->dirty) {
        if (memcmp(&old, &now, sizeof(now)) == 0) {
            snip_rect_t r = layer->dirty_rect;
            if (!empty_rect(r)) {
                r.left += now.left;
                r.right += now.left;
                r.top += now.top;
                r.bottom += now.top;
                add_damage(damage, intersect_rect(now, r));
            }
            return;
        }
        snip_rect_t same = intersect_rect(old, now);
        if (layer->is_solid && !empty_rect(same)) {
            add_strips(damage, old, same);
            add_strips(damage, now, same);
            return;
        }
    }
    if (layer->prev_visible) add_damage(damage, old);
    if (layer->visible) add_damage(damage, now);
}

/* Restore captured pixels, then composite visible layers in z-order inside one strip. */
static void composite_rect(win_display_slot_t *slot, snip_rect_t dirty, uint32_t *output, size_t pitch) {
    size_t stride = (size_t)slot->screen_stride;
    size_t width = (size_t)(dirty.right - dirty.left);
    /* The four disjoint dim masks surround the selection. Any one can cover
     * the entire strip, so read and darken it in one pass in that case. */
    int first = SNIP_LAYER_DIM_TOP;
    for (int k = first; !slot->rotated && k <= SNIP_LAYER_DIM_RIGHT; k++) {
        const win_layer_t *mask = &slot->layers[k];
        if (mask->visible && mask->opacity == 255 && mask->is_solid && mask->solid_bgra == 0x70000000u &&
            mask->frame.left <= dirty.left && mask->frame.top <= dirty.top &&
            mask->frame.right >= dirty.right && mask->frame.bottom >= dirty.bottom) {
            first = SNIP_LAYER_CANVAS;
            break;
        }
    }
    size_t rows = (size_t)(dirty.bottom - dirty.top);
    const uint32_t *base = slot->screen_pixels + (size_t)dirty.top * stride + dirty.left;
    size_t span = width;
    if (width == stride && width == pitch) { span *= rows; rows = 1; }
    for (size_t i = 0; i < rows; i++) {
        uint32_t *dst = output + i * pitch;
        if (first == SNIP_LAYER_CANVAS) snip_core_dim_row(dst, base + i * stride, span);
        else memcpy(dst, base + i * stride, span * sizeof(uint32_t));
    }

    for (int32_t k = first; k < SNIP_LAYER_COUNT; k++) {
        if (slot->rotated) {
            if (k < SNIP_LAYER_CANVAS) continue;
            if (k == SNIP_LAYER_FRAME_TOP) {
                snip_core_rotation_band(slot->corners, dirty, output, slot->screen_pixels,
                                        stride, pitch, slot->scale_factor, slot->layers[k].solid_bgra & 0xffffff);
            }
        }
        const win_layer_t *layer = &slot->layers[k];
        if (!layer->visible || layer->opacity == 0) continue;
        snip_rect_t r = intersect_rect(dirty, layer->frame);
        if (!layer->is_solid) {
            if (layer->pixels == NULL) continue;
            r.right = min(r.right, layer->frame.left + layer->width);
            r.bottom = min(r.bottom, layer->frame.top + layer->height);
        }
        if (empty_rect(r)) continue;

        uint32_t *dst = output + (size_t)(r.top - dirty.top) * pitch + (size_t)(r.left - dirty.left);
        const uint32_t *src = layer->is_solid ? NULL :
            layer->pixels + (size_t)(r.top - layer->frame.top) * layer->width + (r.left - layer->frame.left);
        snip_core_blend_layer(dst, pitch, src, layer->width, r.right - r.left, r.bottom - r.top,
                              layer->solid_bgra, layer->opacity);
    }
}

/* Pack narrow updates into a single blit; large areas reuse the same 64-row scratch. */
static bool present_rect(win_display_slot_t *slot, HDC dc, snip_rect_t rect) {
    if (empty_rect(rect)) return true;
    int32_t width = rect.right - rect.left;
    if (slot->back_dc) {
        return BitBlt(dc, rect.left, rect.top, width, rect.bottom - rect.top,
                      slot->back_dc, rect.left, rect.top, SRCCOPY) != 0;
    }
    int32_t rows = max(slot->pixel_width, slot->pixel_height) * BAND_HEIGHT / width;
    BITMAPINFO bmi = { 0 };
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = width;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    while (rect.top < rect.bottom) {
        snip_rect_t band = rect;
        band.bottom = min(rect.top + rows, rect.bottom);
        int32_t height = band.bottom - band.top;
        bmi.bmiHeader.biHeight = -height;
        composite_rect(slot, band, slot->back_pixels, width);
        if (!SetDIBitsToDevice(dc, rect.left, rect.top, width, height, 0, 0, 0, height,
                               slot->back_pixels, &bmi, DIB_RGB_COLORS)) return false;
        rect.top = band.bottom;
    }
    return true;
}

static snip_rect_t corner_bounds(const snip_point_t corners[4], int pad) {
    snip_rect_t box = { corners[0].x, corners[0].y, corners[0].x, corners[0].y };
    for (int i = 1; i < 4; i++) {
        box.left = min(box.left, corners[i].x);
        box.top = min(box.top, corners[i].y);
        box.right = max(box.right, corners[i].x);
        box.bottom = max(box.bottom, corners[i].y);
    }
    return (snip_rect_t){box.left-pad, box.top-pad, box.right+pad, box.bottom+pad};
}

/* Return the same overlay to software painting, including after device loss.
 * The redirected surface needs a whole frame before any incremental damage. */
static bool software_overlay(win_display_slot_t *slot) {
    /* An unmappable first frame is handled once by the owner at commit. */
    if (!win_read_pixels(slot)) return false;
    win_scene_close(&slot->scene, false);
    HWND hwnd = slot->overlay_hwnd;
    LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if (ex & WS_EX_NOREDIRECTIONBITMAP) {
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex & ~WS_EX_NOREDIRECTIONBITMAP);
        SetWindowPos(hwnd, NULL, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER | SWP_FRAMECHANGED);
    }
    slot->layers[SNIP_LAYER_BACKGROUND].dirty = true;
    return true;
}

static void remember_layers(win_display_slot_t *slot) {
    for (int k = 0; k < SNIP_LAYER_COUNT; ++k) {
        win_layer_t *l = &slot->layers[k];
        l->prev_visible = l->visible;
        l->prev_frame = l->frame;
        l->dirty = false;
        l->dirty_rect = (snip_rect_t){ 0 };
    }
    slot->patch_count = 0;
}

/* Commit only changed strips. A single bounding box covers almost all of a 4K drag. */
static bool present_display(win_display_slot_t *slot) {
    if (slot->read_failed) return false;
    if (!slot->overlay_hwnd || !slot->back_pixels) return true;
    damage_t damage;
    damage.count = 0;
    damage.bounds = (snip_rect_t){ 0, 0, slot->pixel_width, slot->pixel_height };
    snip_point_t points[4];
    bool rotated = snip_core_rotation(slot->display_index, points);
    if (slot->scene) {
        bool presented = !slot->screen_dib && !rotated && win_scene_present(slot);
        remember_layers(slot);
        if (presented) return true;
        slot->rotated = rotated;
        if (rotated) memcpy(slot->corners, points, sizeof(points));
        return software_overlay(slot);

    }
    if (rotated != slot->rotated || (rotated && memcmp(slot->corners, points, sizeof(points)))) {
        int pad = 2 + (int)(slot->scale_factor * 2);
        if (slot->rotated) add_damage(&damage, corner_bounds(slot->corners, pad));
        if (rotated) {
            memcpy(slot->corners, points, sizeof(points));
            add_damage(&damage, corner_bounds(points, pad));
        }
        slot->rotated = rotated;
    }
    for (int32_t k = SNIP_LAYER_BACKGROUND; k < SNIP_LAYER_COUNT; k++) {
        win_layer_t *layer = &slot->layers[k];
        if (k == SNIP_LAYER_CANVAS && layer->visible && layer->prev_visible && !layer->dirty &&
            memcmp(&layer->frame, &layer->prev_frame, sizeof(layer->frame)) == 0) {
            for (unsigned i = 0; i < slot->patch_count; ++i) {
                snip_rect_t r = slot->patches[i];
                r.left += layer->frame.left; r.right += layer->frame.left;
                r.top += layer->frame.top; r.bottom += layer->frame.top;
                add_damage(&damage, intersect_rect(layer->frame, r));
            }
        } else collect_damage(&damage, layer);
        layer->prev_visible = layer->visible;
        layer->prev_frame = layer->frame;
        layer->dirty = false;
        layer->dirty_rect = (snip_rect_t){ 0 };
    }
    slot->patch_count = 0;
    if (!damage.count) return true;
    if (slot->staged || (!slot->editor_dib && !IsWindowVisible(slot->overlay_hwnd))) return true;
    if (!slot->back_dc && !slot->editor_dib && (rotated || slot->layers[SNIP_LAYER_CANVAS].visible) &&
        win_prepare_backbuffer(slot)) {
        damage.rects[0] = damage.bounds;
        damage.count = 1;
    }
    if (slot->editor_dib || slot->back_dc) {
        /* Only composite the damaged pixels. The retained surface already
         * contains everything between the strips. */
        snip_rect_t box = damage.rects[0];
        for (int i = 0; i < damage.count; ++i) {
            snip_rect_t r = damage.rects[i];
            box = union_rect(box, r);
            composite_rect(slot, r, slot->back_pixels + (size_t)r.top * slot->pixel_width + r.left, slot->pixel_width);
        }
        if (slot->back_dc) {
            HDC screen = GetDC(slot->overlay_hwnd);
            if (!screen || !present_rect(slot, screen, box)) InvalidateRect(slot->overlay_hwnd, NULL, FALSE);
            if (screen) ReleaseDC(slot->overlay_hwnd, screen);
            GdiFlush();
            return true;
        }
        HDC dc = CreateCompatibleDC(NULL);
        POINT origin = {0};
        SIZE size = {slot->pixel_width, slot->pixel_height};
        RECT dirty = {box.left, box.top, box.right, box.bottom};
        BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
        UPDATELAYEREDWINDOWINFO info = {sizeof(info), NULL, NULL, &size, dc, &origin, 0, &blend, ULW_ALPHA, &dirty};
        if (!dc || !SelectObject(dc, slot->editor_dib) || !UpdateLayeredWindowIndirect(slot->overlay_hwnd, &info))
            PostMessageW(slot->overlay_hwnd, WM_CLOSE, 0, 0);
        if (dc) DeleteDC(dc);
        return true;
    }
    HDC dc = GetDC(slot->overlay_hwnd);
    if (dc != NULL) {
        for (int32_t i = 0; i < damage.count; i++) {
            if (!present_rect(slot, dc, damage.rects[i])) {
                InvalidateRect(slot->overlay_hwnd, NULL, FALSE);
                break;
            }
        }
        ReleaseDC(slot->overlay_hwnd, dc);
    } else {
        InvalidateRect(slot->overlay_hwnd, NULL, FALSE);
    }
    return true;
}

/* Parent native dialogs to the current overlay, including on secondary displays. */
static HWND dialog_owner(win_context_t *win) {
    HWND active = GetActiveWindow();
    for (int32_t i = 0; i < win->display_count; i++) {
        if (win->slots[i].overlay_hwnd == active) return active;
    }
    return win->display_count > 0 ? win->slots[0].overlay_hwnd : win->prefs_hwnd;
}

typedef struct {
    snip_exit_source_t source;
    bool editing, keep;
    BOOL dark;
    HFONT font;
} leave_prompt_t;

/* The second click in a double-click can arrive after the modal dialog
 * has gone. Only guard clicks at the position of its dismissal. */
static DWORD leave_time;
static POINT leave_point;

static INT_PTR CALLBACK leave_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    leave_prompt_t *p = (leave_prompt_t *)GetWindowLongPtrW(hwnd, DWLP_USER);
    if (msg == WM_INITDIALOG) {
        p = (leave_prompt_t *)lp;
        SetWindowLongPtrW(hwnd, DWLP_USER, lp);
        DwmSetWindowAttribute(hwnd, 20, &p->dark, sizeof(p->dark));
        p->font = CreateFontW(-MulDiv(14, GetDpiForWindow(hwnd), 96), 0, 0, 0, FW_NORMAL, 0, 0, 0,
                              DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, DEFAULT_PITCH, win_ui_face());
        for (HWND child = GetWindow(hwnd, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
            if (p->font) SendMessageW(child, WM_SETFONT, (WPARAM)p->font, FALSE);
            if (p->dark) SetWindowTheme(child, L"DarkMode_Explorer", NULL);
        }
        win_label_t buf;
        SetDlgItemTextW(hwnd, IDC_LEAVE_TEXT, win_label(buf, p->editing ? WL_DISCARD_CHANGES_AND_LEAVE_THE_EDITOR : WL_LEAVE_THIS_CAPTURE));
        SetDlgItemTextW(hwnd, IDOK, win_label(buf, WL_LEAVE));
        SetDlgItemTextW(hwnd, IDCANCEL, win_label(buf, p->editing ? WL_KEEP_EDITING : WL_KEEP_CAPTURING));
        if (p->source == SNIP_EXIT_CLOSE) {
            ShowWindow(GetDlgItem(hwnd, IDC_LEAVE_ASK), SW_HIDE);
        } else {
            SetDlgItemTextW(hwnd, IDC_LEAVE_ASK, win_label(buf, p->source == SNIP_EXIT_RIGHT ?
                            WL_CONFIRM_EXIT_WITH_A_RIGHT_CLICK : WL_CONFIRM_NEXT_TIME_I_EXIT_WITH_ESC));
            CheckDlgButton(hwnd, IDC_LEAVE_ASK, BST_CHECKED);
        }
        SendMessageW(hwnd, DM_SETDEFID, IDCANCEL, 0);
        SetFocus(GetDlgItem(hwnd, IDCANCEL));
        return FALSE;
    }
    if (msg == WM_DRAWITEM && p) {
        const DRAWITEMSTRUCT *item = (const DRAWITEMSTRUCT *)lp;
        HDC dc = item->hDC;
        RECT box = item->rcItem;
        bool active = (item->itemState & ODS_FOCUS) != 0;
        COLORREF fill = active ? RGB(13, 103, 197) : p->dark ? RGB(64, 64, 64) : RGB(222, 222, 222);
        if (item->itemState & ODS_SELECTED) fill = RGB(8, 77, 149);
        SetDCBrushColor(dc, fill);
        FillRect(dc, &box, GetStockObject(DC_BRUSH));
        SetTextColor(dc, active || p->dark || (item->itemState & ODS_SELECTED) ? RGB(255, 255, 255) : RGB(24, 24, 24));
        SetBkMode(dc, TRANSPARENT);
        win_label_t text;
        GetWindowTextW(item->hwndItem, text, ARRAYSIZE(text));
        HGDIOBJ old = p->font ? SelectObject(dc, p->font) : NULL;
        DrawTextW(dc, text, -1, &box, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        if (old) SelectObject(dc, old);
        return TRUE;
    }
    if (p && p->dark && (msg == WM_CTLCOLORDLG || msg == WM_CTLCOLORSTATIC || msg == WM_CTLCOLORBTN)) {
        HDC dc = (HDC)wp;
        SetTextColor(dc, RGB(245,245,245));
        SetBkColor(dc, RGB(35,35,35));
        SetDCBrushColor(dc, RGB(35,35,35));
        return (INT_PTR)GetStockObject(DC_BRUSH);
    }
    if (msg == WM_COMMAND && p && (LOWORD(wp) == IDOK || LOWORD(wp) == IDCANCEL)) {
        if (p->source != SNIP_EXIT_CLOSE) p->keep = IsDlgButtonChecked(hwnd, IDC_LEAVE_ASK) == BST_CHECKED;
        if (lp && GetCursorPos(&leave_point) && WindowFromPoint(leave_point) == (HWND)lp) leave_time = GetTickCount();
        EndDialog(hwnd, LOWORD(wp));
        return TRUE;
    }
    return FALSE;
}

bool win_confirm_exit(void *ctx, snip_exit_source_t source, bool editing) {
    if (dialog_open) return false;
    leave_prompt_t prompt = {source, editing, true, snip_core_is_dark_theme(), NULL};
    dialog_open = true;
    INT_PTR result = DialogBoxParamW(GetModuleHandleW(NULL), MAKEINTRESOURCEW(IDD_LEAVE),
                                     dialog_owner(ctx), leave_proc, (LPARAM)&prompt);
    if (prompt.font) DeleteObject(prompt.font);
    dialog_open = false;
    if (!prompt.keep && !snip_core_disable_exit_ask(source)) {
        win_label_t text;
        win_notice(win_label(text, WL_SAVE_FAILED), 2200);
    }
    return result == IDOK;
}

/* The core stores 0xRRGGBB; CHOOSECOLOR uses a Windows COLORREF (0xBBGGRR). */
bool win_choose_color(void *ctx, uint32_t *rgb) {
    static COLORREF custom[16];
    if (!rgb || dialog_open) return false;
    CHOOSECOLORW cc = { 0 };
    cc.lStructSize = sizeof(cc);
    cc.hwndOwner = dialog_owner(ctx);
    cc.rgbResult = RGB(*rgb >> 16, *rgb >> 8, *rgb);
    cc.lpCustColors = custom;
    cc.Flags = CC_RGBINIT | CC_FULLOPEN;
    dialog_open = true;
    BOOL chosen = ChooseColorW(&cc);
    dialog_open = false;
    if (chosen) *rgb = RGB(GetBValue(cc.rgbResult), GetGValue(cc.rgbResult), GetRValue(cc.rgbResult));
    return chosen != FALSE;
}

/* Cache one native image per tool. Only a DPI or stroke change rebuilds it. */
static HCURSOR tool_cursor(HWND hwnd, snip_cursor_t kind, int width) {
    static struct { HCURSOR handle; int side; } cache[3];
    int i = kind == SNIP_CURSOR_ROTATE ? 0 : kind == SNIP_CURSOR_MARKER ? 1 : 2;
    int side;
    if (kind == SNIP_CURSOR_MARKER) {
        side = max(1, min(width, 508)) + 4;
    } else {
        UINT dpi = GetDpiForWindow(hwnd);
        side = kind == SNIP_CURSOR_ROTATE ? MulDiv(24, dpi, 96) : GetSystemMetricsForDpi(SM_CXCURSOR, dpi);
        side = max(16, min(side, 128));
    }
    if (cache[i].side == side) return cache[i].handle;
    HCURSOR next = NULL;
    uint32_t *pixels = NULL;
    ICONINFO info = {0};
    if (kind == SNIP_CURSOR_PICKER) {
        // Aim at the tip of the shared 20-unit eyedropper glyph.
        info.xHotspot = MulDiv(side, 27, 200);
        info.yHotspot = MulDiv(side, 173, 200);
    } else info.xHotspot = info.yHotspot = (DWORD)(side / 2);
    info.hbmColor = win_bitmap(side, side, &pixels);
    info.hbmMask = CreateBitmap(side, side, 1, 1, NULL);
    if (info.hbmColor && info.hbmMask) {
        snip_core_draw_cursor(kind, pixels, side);
        next = CreateIconIndirect(&info);
    }
    if (info.hbmMask) DeleteObject(info.hbmMask);
    if (info.hbmColor) DeleteObject(info.hbmColor);
    if (next) {
        HCURSOR old = cache[i].handle;
        if (old) {
            if (GetCursor() == old) SetCursor(next);
            DestroyCursor(old);
        }
        cache[i].handle = next;
        cache[i].side = side;
    }
    return cache[i].side == side ? cache[i].handle : LoadCursorW(NULL, IDC_CROSS);
}

static void overlay_cursor(HWND hwnd, int32_t display, POINT pt) {
    int32_t width = 0;
    snip_cursor_t kind = snip_core_overlay_cursor(display, pt.x, pt.y, &width);
    LPCWSTR id;
    switch (kind) {
        case SNIP_CURSOR_HAND: id = IDC_HAND; break;
        case SNIP_CURSOR_CROSS: id = IDC_CROSS; break;
        case SNIP_CURSOR_MOVE: id = IDC_SIZEALL; break;
        case SNIP_CURSOR_TEXT: id = IDC_IBEAM; break;
        case SNIP_CURSOR_RESIZE_WE: id = IDC_SIZEWE; break;
        case SNIP_CURSOR_RESIZE_NS: id = IDC_SIZENS; break;
        case SNIP_CURSOR_RESIZE_NWSE: id = IDC_SIZENWSE; break;
        case SNIP_CURSOR_RESIZE_NESW: id = IDC_SIZENESW; break;
        case SNIP_CURSOR_ROTATE:
        case SNIP_CURSOR_MARKER:
        case SNIP_CURSOR_PICKER:
            SetCursor(tool_cursor(hwnd, kind, width));
            return;
        default: id = IDC_ARROW; break;
    }
    SetCursor(LoadCursorW(NULL, id));
}

/* Capture suppresses WM_SETCURSOR. A key or wheel can also change the tool
 * while the mouse is still. Leave dialogs and dismissed overlays alone. */
static void refresh_cursor(HWND hwnd, int32_t display) {
    POINT pt;
    if (dialog_open || !IsWindowVisible(hwnd) || !GetCursorPos(&pt)) return;
    if (GetCapture() != hwnd && WindowFromPoint(pt) != hwnd) return;
    if (ScreenToClient(hwnd, &pt)) overlay_cursor(hwnd, display, pt);
}

bool win_exclude_from_capture(HWND hwnd) {
    DWORD affinity = 0;
    return SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) &&
           GetWindowDisplayAffinity(hwnd, &affinity) && affinity == WDA_EXCLUDEFROMCAPTURE;
}

/* The input surface and readout must both be absent from the next tile. */
static bool exclude_picker(HWND hwnd, BYTE opacity) {
    return SetLayeredWindowAttributes(hwnd, 0, opacity, LWA_ALPHA) && win_exclude_from_capture(hwnd);
}

static LRESULT CALLBACK picker_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_NCHITTEST) return HTTRANSPARENT;
    if (msg == WM_ERASEBKGND) return 1;
    if (msg == WM_PAINT) {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(hwnd, &ps);
        win_layer_t *layer = (win_layer_t *)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
        if (layer && layer->pixels) {
            int w = layer->width, h = layer->height;
            BITMAPINFO bmi = {0};
            bmi.bmiHeader = (BITMAPINFOHEADER){sizeof(BITMAPINFOHEADER), w, -h, 1, 32, BI_RGB, 0, 0, 0, 0, 0};
            SetDIBitsToDevice(dc, 0, 0, w, h, 0, 0, 0, h, layer->pixels, &bmi, DIB_RGB_COLORS);
        }
        EndPaint(hwnd, &ps);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void show_picker(win_context_t *win) {
    HWND popup = win->picker_popup;
    for (int i = 0; i < win->display_count; ++i) {
        win_display_slot_t *slot = &win->slots[i];
        win_layer_t *layer = &slot->layers[SNIP_LAYER_MAGNIFIER];
        if (!layer->visible || !layer->pixels) continue;
        SetWindowLongPtrW(popup, GWLP_USERDATA, (LONG_PTR)layer);
        SetWindowPos(popup, HWND_TOPMOST, slot->monitor_rect.left + layer->frame.left,
                     slot->monitor_rect.top + layer->frame.top, layer->width, layer->height,
                     SWP_NOACTIVATE | SWP_SHOWWINDOW);
        RedrawWindow(popup, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW);
        return;
    }
}

/* Release clipboard ownership before an IME commit can repaint the overlay. */
static void paste_annotation_text(HWND hwnd) {
    if (!OpenClipboard(hwnd)) return;
    HANDLE data = GetClipboardData(CF_UNICODETEXT);
    const WCHAR *text = data ? GlobalLock(data) : NULL;
    char *utf8 = NULL;
    int len = 0;
    if (text) {
        size_t cap = GlobalSize(data) / sizeof(WCHAR), n = 0;
        while (n < cap && n < INT_MAX && text[n]) ++n;
        if (n && n < cap && n < INT_MAX) {
            int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, (int)n, NULL, 0, NULL, NULL);
            if (bytes && (utf8 = malloc((size_t)bytes)))
                len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, (int)n, utf8, bytes, NULL, NULL);
        }
        GlobalUnlock(data);
    }
    CloseClipboard();
    if (len) snip_core_paste_text(utf8, (size_t)len);
    free(utf8);
}

/* Keep one empty window for F1. The message-only daemon cannot receive
 * Explorer's top-level TaskbarCreated broadcast. */
static void create_capture_window(HINSTANCE instance, int i) {
    HWND hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, OVERLAY_CLASS, L"sniplite",
                                     WS_POPUP, 0, 0, 1, 1, NULL, NULL, instance, NULL);
    capture_windows[i] = hwnd;
    if (!i && hwnd && taskbar_created)
        ChangeWindowMessageFilterEx(hwnd, taskbar_created, MSGFLT_ALLOW, NULL);
}

/* Dispatch overlay window input messages directly into the shared Zig core. */
static LRESULT CALLBACK overlay_wnd_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    /* Collapse display changes from the same reconnect into one rebuild. */
    if (hwnd == capture_windows[0] && msg == WM_DISPLAYCHANGE) {
        if (!SetTimer(hwnd, DISPLAY_TIMER, 180, NULL)) win_capture_changed();
    } else if (hwnd == capture_windows[0] && msg == WM_TIMER && wparam == DISPLAY_TIMER) {
        KillTimer(hwnd, DISPLAY_TIMER);
        win_capture_changed();
        return 0;
    }
    if (msg == taskbar_created && msg && hwnd == capture_windows[0]) {
        win_tray_restore();
        return 0;
    }
    win_display_slot_t *slot = (win_display_slot_t *)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if (!slot) {
        if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
        /* Reserve single-key shortcuts for the overlay until text entry. */
        if (msg == WM_CREATE) {
            BOOL disable = TRUE;
            DwmSetWindowAttribute(hwnd, DWMWA_TRANSITIONS_FORCEDISABLED, &disable, sizeof(disable));
            ImmAssociateContext(hwnd, NULL);
        }
        if (msg == WM_NCDESTROY) {
            for (int i = 0; i < SNIP_MAX_DISPLAYS; i++) {
                if (hwnd == gpu_windows[i]) gpu_windows[i] = NULL;
                if (hwnd != capture_windows[i]) continue;
                capture_windows[i] = NULL;
                if (!i) create_capture_window((HINSTANCE)GetWindowLongPtrW(hwnd, GWLP_HINSTANCE), i);
                break;
            }
        }
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    int32_t disp_idx = slot->display_index;
    if (dialog_open && ((msg >= WM_MOUSEFIRST && msg <= WM_MOUSELAST) ||
                        (msg >= WM_KEYFIRST && msg <= WM_KEYLAST) || msg == WM_CLOSE)) return 0;

    switch (msg) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            if (slot->editor_dib || slot->scene) return DefWindowProcW(hwnd, msg, wparam, lparam);
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            RECT r = ps.rcPaint;
            snip_rect_t full = { 0, 0, slot->pixel_width, slot->pixel_height };
            snip_rect_t update = { r.left, r.top, r.right, r.bottom };
            if (!slot->screen_pixels) FillRect(dc, &r, GetStockObject(BLACK_BRUSH));
            else present_rect(slot, dc, intersect_rect(full, update));
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_SETCURSOR: {
            if (dialog_open || (HWND)wparam != hwnd || LOWORD(lparam) != HTCLIENT) break;
            POINT pt;
            if (!GetCursorPos(&pt) || !ScreenToClient(hwnd, &pt)) break;
            overlay_cursor(hwnd, disp_idx, pt);
            return TRUE;
        }
        case WM_TIMER:
            if (wparam == 95) snip_core_tick((double)GetTickCount64());
            return 0;
        case WM_MOUSEMOVE: {
            snip_pointer_event_t ev = {
                disp_idx, SNIP_POINTER_MOVE, SNIP_BUTTON_NONE,
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam), 0.0f, pointer_modifiers()
            };
            snip_core_on_pointer(&ev);
            return 0;
        }
        case WM_LBUTTONDBLCLK:
        case WM_LBUTTONDOWN: {
            if (leave_time) {
                DWORD since = GetTickCount() - leave_time;
                leave_time = 0;
                POINT pt = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
                if (since <= GetDoubleClickTime() && ClientToScreen(hwnd, &pt) &&
                    labs(pt.x - leave_point.x) <= GetSystemMetrics(SM_CXDOUBLECLK) &&
                    labs(pt.y - leave_point.y) <= GetSystemMetrics(SM_CYDOUBLECLK)) return 0;
            }
            SetCapture(hwnd);
            slot->dragging = true;
            snip_pointer_event_t ev = {
                disp_idx, msg == WM_LBUTTONDBLCLK ? SNIP_POINTER_DOUBLE_CLICK : SNIP_POINTER_DOWN, SNIP_BUTTON_LEFT,
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam), 0.0f, pointer_modifiers()
            };
            snip_core_on_pointer(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_CAPTURECHANGED:
            if (slot->dragging) {
                slot->dragging = false;
                if (!dialog_open) snip_core_pointer_capture_lost();
            }
            return 0;
        case WM_LBUTTONUP: {
            if (!slot->dragging) return 0;
            slot->dragging = false;
            if (GetCapture() == hwnd) ReleaseCapture();
            snip_pointer_event_t ev = {
                disp_idx, SNIP_POINTER_UP, SNIP_BUTTON_LEFT,
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam), 0.0f, pointer_modifiers()
            };
            snip_core_on_pointer(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_RBUTTONUP: {
            snip_pointer_event_t ev = {
                disp_idx, SNIP_POINTER_DOWN, SNIP_BUTTON_RIGHT,
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam), 0.0f, pointer_modifiers()
            };
            snip_core_on_pointer(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_MBUTTONUP: {
            snip_pointer_event_t ev = {
                disp_idx, SNIP_POINTER_DOWN, SNIP_BUTTON_MIDDLE,
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam), 0.0f, pointer_modifiers()
            };
            snip_core_on_pointer(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_MOUSEWHEEL: {
            POINT pt = { GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam) };
            ScreenToClient(hwnd, &pt);
            snip_pointer_event_t ev = {
                disp_idx, SNIP_POINTER_WHEEL, SNIP_BUTTON_NONE,
                pt.x, pt.y, (float)GET_WHEEL_DELTA_WPARAM(wparam) / 120.0f, pointer_modifiers()
            };
            snip_core_on_pointer(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_KILLFOCUS:
            slot->high_surrogate = 0;
            slot->composing = false;
            break;
        case WM_IME_SETCONTEXT:
            /* The overlay has no IME until the first text caret. */
            if (wparam && !slot->text_input) return 0;
            break;
        case WM_IME_STARTCOMPOSITION:
        case WM_IME_ENDCOMPOSITION:
            slot->composing = slot->text_input && msg == WM_IME_STARTCOMPOSITION;
            break;
        case WM_KEYUP:
        case WM_SYSKEYUP: {
            /* Releasing a snap modifier can change a stationary drag. */
            if (wparam != VK_MENU && (wparam != VK_SHIFT || !GetCapture())) break;
            snip_key_event_t ev = { disp_idx, SNIP_KEY_UNKNOWN, win_modifiers(), false, (uint32_t)wparam };
            snip_core_on_key(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_CLOSE:
            wparam = VK_ESCAPE;
            /* fall through */
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            /* A candidate selection owns Enter, Esc and the navigation keys.
             * DefWindowProc delivers the committed text through WM_CHAR. */
            if (msg == WM_KEYDOWN && (slot->composing || wparam == VK_PROCESSKEY)) break;
            if (lparam & (1u << 30)) {
                int picker = snip_core_picker_mode();
                if (picker == 1 || picker == 2 || wparam == VK_SHIFT || wparam == VK_TAB ||
                    wparam == VK_ESCAPE || wparam == VK_RETURN) return 0;
            }
            if (msg == WM_SYSKEYDOWN && wparam == VK_F4) wparam = VK_ESCAPE;
            snip_key_event_t ev = { disp_idx, translate_vk(wparam), win_modifiers(), true, (uint32_t)wparam };
            if (ev.modifiers & SNIP_MOD_SUPER) break;
            snip_rect_t caret;
            if (wparam == 'V' && (ev.modifiers & (SNIP_MOD_CTRL | SNIP_MOD_ALT)) == SNIP_MOD_CTRL &&
                snip_core_text_caret(disp_idx, &caret)) {
                paste_annotation_text(hwnd);
                return 0;
            }
            snip_core_on_key(&ev);
            refresh_cursor(hwnd, disp_idx);
            return 0;
        }
        case WM_CHAR: {
            wchar_t wc = (wchar_t)wparam;
            if (IS_HIGH_SURROGATE(wc)) {
                slot->high_surrogate = wc;
                return 0;
            }
            wchar_t pair[2] = { slot->high_surrogate, wc };
            slot->high_surrogate = 0;
            if (wc >= 32 && wc != 127) {
                char utf8[8];
                int units = pair[0] && IS_LOW_SURROGATE(wc) ? 2 : 1;
                int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, pair + 2 - units, units, utf8, sizeof(utf8), NULL, NULL);
                if (n > 0) {
                    snip_core_on_text_input(utf8, (size_t)n);
                }
            }
            return 0;
        }
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

/* Register the borderless overlay window class once at startup. */
bool win_overlay_register_class(HINSTANCE instance) {
    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.style = CS_DBLCLKS;
    wc.lpfnWndProc = overlay_wnd_proc;
    wc.hInstance = instance;
    wc.hCursor = LoadCursorW(NULL, IDC_CROSS);
    wc.lpszClassName = OVERLAY_CLASS;
    if (!RegisterClassExW(&wc)) return false;
    taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    create_capture_window(instance, 0);
    return true;
}

/* A primed window must never have a GDI bitmap or a previous desktop.
 * Keep the software pool separate for mixed HDR and SDR configurations. */
static HWND gpu_window(int i) {
    if (!gpu_windows[i])
        gpu_windows[i] = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOREDIRECTIONBITMAP,
                                         OVERLAY_CLASS, L"sniplite", WS_POPUP, 0, 0, 1, 1,
                                         NULL, NULL, GetModuleHandleW(NULL), NULL);
    return gpu_windows[i];
}

void win_overlay_prepare(HINSTANCE instance) {
    int count = min(GetSystemMetrics(SM_CMONITORS), SNIP_MAX_DISPLAYS);
    for (int i = 1; i < count; ++i) create_capture_window(instance, i);
    if (!snip_core_settings().capture_gdi)
        for (int i = 0; i < count; ++i) gpu_window(i);
}

/* Overlap the first desktop refresh with displaying empty targets. Never
 * activate them until the complete frozen image is ready for input. */
void win_overlay_prime(const RECT *bounds, int n, HWND *windows) {
    const UINT flags = SWP_NOACTIVATE | SWP_NOREDRAW | SWP_NOCOPYBITS | SWP_SHOWWINDOW;
    for (int i = 0; i < n; ++i)
        if (!gpu_window(i)) return;
    bool ok;
    if (n == 1) {
        RECT r = bounds[0];
        ok = SetWindowPos(gpu_windows[0], HWND_TOPMOST, r.left, r.top, r.right - r.left, r.bottom - r.top, flags);
    } else {
        HDWP pos = BeginDeferWindowPos(n);
        for (int i = 0; i < n && pos; ++i) {
            RECT r = bounds[i];
            pos = DeferWindowPos(pos, gpu_windows[i], HWND_TOPMOST, r.left, r.top,
                                 r.right - r.left, r.bottom - r.top, flags);
        }
        ok = pos && EndDeferWindowPos(pos);
    }
    if (ok) {
        memcpy(windows, gpu_windows, n * sizeof(*windows));
    } else {
        for (int i = 0; i < n; ++i) ShowWindow(gpu_windows[i], SW_HIDE);
    }
}

/* Let DWM allocate the first window in parallel with the GDI readback.
 * If cloaking is unavailable, keep it hidden until after the capture. */
static bool cloak(HWND hwnd, BOOL value) {
    return SUCCEEDED(DwmSetWindowAttribute(hwnd, DWMWA_CLOAK, &value, sizeof(value)));
}

void win_overlay_stage(win_display_slot_t *slot) {
    HWND capture_window = capture_windows[slot->display_index];
    if (!capture_window || !cloak(capture_window, TRUE)) return;
    slot->staged = true;
    slot->overlay_hwnd = capture_window;
    LONG_PTR ex = GetWindowLongPtrW(capture_window, GWL_EXSTYLE);
    if (ex & WS_EX_NOREDIRECTIONBITMAP)
        SetWindowLongPtrW(capture_window, GWL_EXSTYLE, ex & ~WS_EX_NOREDIRECTIONBITMAP);
    if (!SetWindowPos(capture_window, HWND_TOPMOST, slot->monitor_rect.left, slot->monitor_rect.top,
                      slot->pixel_width, slot->pixel_height, SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_FRAMECHANGED))
        win_overlay_release(slot);
}

/* Keep overlays hidden until all layers have been configured. */
bool win_overlay_open(win_context_t *win) {
    assert(win != NULL);
    bool live = win->display_count > 0 && !win->slots[0].screen_pixels && !win->slots[0].staging;
    if (live) {
        WNDCLASSW wc = {0};
        wc.hInstance = win->instance;
        wc.lpszClassName = L"sniplite_next.picker";
        wc.lpfnWndProc = picker_proc;
        if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
        win->picker_popup = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE |
                                            WS_EX_LAYERED | WS_EX_TRANSPARENT, wc.lpszClassName, L"",
                                            WS_POPUP, 0, 0, 1, 1, NULL, NULL, win->instance, NULL);
        if (!win->picker_popup || !exclude_picker(win->picker_popup, 255)) return false;
    }
    for (int32_t i = 0; i < win->display_count; i++) {
        win_display_slot_t *slot = &win->slots[i];
        bool layered = live || slot->editor_dib;
        HWND hwnd = layered ? NULL : capture_windows[i];
        int x = slot->monitor_rect.left, y = slot->monitor_rect.top;
        if (slot->primed) {
            hwnd = slot->overlay_hwnd;
        } else if (hwnd) {
            LONG_PTR flags = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
            LONG_PTR wanted =
                slot->scene ? flags | WS_EX_NOREDIRECTIONBITMAP : flags & ~WS_EX_NOREDIRECTIONBITMAP;
            if (flags != wanted) SetWindowLongPtrW(hwnd, GWL_EXSTYLE, wanted);
            if (!slot->staged &&
                !SetWindowPos(hwnd, HWND_TOPMOST, x, y, slot->pixel_width, slot->pixel_height,
                              SWP_NOACTIVATE | SWP_NOCOPYBITS | (wanted != flags ? SWP_FRAMECHANGED : 0)))
                return false;
        } else {
            DWORD style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | (layered ? WS_EX_LAYERED : 0);
            hwnd = CreateWindowExW(style, OVERLAY_CLASS, L"sniplite", WS_POPUP, x, y,
                                    slot->pixel_width, slot->pixel_height, NULL, NULL, win->instance, NULL);
            if (!hwnd) return false;
            if (!layered) capture_windows[i] = hwnd;
        }
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)slot);
        slot->overlay_hwnd = hwnd;
        if (live && !exclude_picker(hwnd, 1)) return false;
    }
    if (snip_core_picker_mode() && win->display_count > 0) {
        SetTimer(win->slots[0].overlay_hwnd, 95, live ? 50 : 200, NULL);
    }
    win->first_frame = true;
    return true;
}

/* Keep the frozen frame while the shell runs its nested dialog loop.
 * A successful save goes straight to win_overlay_close. */
void win_save_panel(void *ctx, bool opening) {
    win_context_t *win = ctx;
    dialog_open = opening;
    if (opening) {
        for (int i = 0; i < win->display_count; ++i)
            ShowWindow(win->slots[i].overlay_hwnd, SW_HIDE);
    } else {
        win->first_frame = true;
        win_layer_commit(win);
    }
}

/* Always return focus on hide. A cloaked window left by a failed capture
 * must never become the next invisible foreground window. */
void win_overlay_release(win_display_slot_t *slot) {
    HWND hwnd = slot->overlay_hwnd;
    if (!hwnd) return;
    win_ime_end(slot);
    slot->dragging = false;
    slot->overlay_hwnd = NULL;
    if (slot->primed || hwnd == capture_windows[slot->display_index]) {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        if (GetCapture() == hwnd) ReleaseCapture();
        KillTimer(hwnd, 95);
        ShowWindow(hwnd, SW_HIDE);
        /* A software fallback gives a primed window a redirection bitmap.
         * Retire that HWND instead of revealing the old bitmap next time. */
        bool reset = (!slot->primed || slot->scene) && win_scene_close(&slot->scene, slot->primed);
        if (slot->staged && !cloak(hwnd, FALSE)) reset = false;
        slot->staged = slot->primed = false;
        if (reset && SetWindowPos(hwnd, NULL, 0, 0, 1, 1, SWP_NOZORDER | SWP_NOACTIVATE)) return;
    }
    DestroyWindow(hwnd);
}

static void close_shades(win_context_t *win) {
    while (win->shade_count) {
        int i = --win->shade_count;
        HWND hwnd = win->shades[i].hwnd;
        ShowWindow(hwnd, SW_HIDE);
        win_scene_close(&win->shades[i].scene, false);
        DestroyWindow(hwnd);
    }
}

void win_overlay_close(win_context_t *win) {
    close_shades(win);
    dialog_open = false;
    if (win->picker_popup) DestroyWindow(win->picker_popup);
    win->picker_popup = NULL;
    /* Hide every screen before waiting for any composition target. */
    if (win->display_count > 1)
        for (int i = 0; i < win->display_count; ++i)
            if (win->slots[i].overlay_hwnd) ShowWindow(win->slots[i].overlay_hwnd, SW_HIDE);
    for (int32_t i = 0; i < win->display_count; i++)
        win_overlay_release(&win->slots[i]);
}

/* Return opaque handle identifying a retained layer. */
snip_layer_handle_t win_layer_get(void *ctx, int32_t display_index, snip_layer_kind_t kind) {
    (void)ctx;
    return encode_handle(display_index, kind);
}

/* Bind background screen buffer handle (already referenced in display slot). */
void win_layer_bind_texture(void *ctx, snip_layer_handle_t layer, void *tex, int32_t w, int32_t h) {
    (void)ctx;
    (void)layer;
    (void)tex;
    (void)w;
    (void)h;
}

/* Configure a layer as a stretched solid premultiplied BGRA color. */
void win_layer_set_solid(void *ctx, snip_layer_handle_t handle, uint32_t premul_bgra) {
    win_context_t *win = (win_context_t *)ctx;
    int32_t d = (int32_t)(handle >> 16) - 1;
    int32_t k = (int32_t)(handle & 0xFFFF);
    if (d < 0 || d >= win->display_count || k < 0 || k >= SNIP_LAYER_COUNT) return;
    win_layer_t *layer = &win->slots[d].layers[k];
    if (layer->is_solid && layer->solid_bgra == premul_bgra) return;
    layer->is_solid = true;
    layer->solid_bgra = premul_bgra;
    layer->dirty = true;
}

/* Copy dirty BGRA surface pixels into the retained layer buffer. */
void win_layer_upload_dirty(void *ctx,
                            snip_layer_handle_t handle,
                            snip_rect_t dirty_rect,
                            const uint32_t *pixels_bgra,
                            int32_t full_width,
                            int32_t full_height,
                            int32_t stride_pixels) {
    win_context_t *win = (win_context_t *)ctx;
    int32_t d = (int32_t)(handle >> 16) - 1;
    int32_t k = (int32_t)(handle & 0xFFFF);
    if (d < 0 || d >= win->display_count || k < 0 || k >= SNIP_LAYER_COUNT) return;
    if (!pixels_bgra || full_width <= 0 || full_height <= 0 || stride_pixels < full_width) return;

    win_layer_t *layer = &win->slots[d].layers[k];
    snip_rect_t full = { 0, 0, full_width, full_height };
    if (layer->is_solid) layer->dirty = true;
    if (win_borrowed_layer(win, k)) {
        /* Only the canvas has subrect uploads. The bars and magnifier
         * replace their image in full, without a second allocation. */
        win_display_slot_t *slot = &win->slots[d];
        assert(stride_pixels == full_width);
        if (stride_pixels != full_width) return;
        if (k != SNIP_LAYER_CANVAS || layer->width != full_width || layer->height != full_height ||
            slot->patch_count == ARRAYSIZE(slot->patches)) layer->dirty = true;
        layer->pixels = (uint32_t *)pixels_bgra;
        layer->width = full_width;
        layer->height = full_height;
        layer->is_solid = false;
        if (!layer->dirty) slot->patches[slot->patch_count++] = intersect_rect(dirty_rect, full);
        return;
    }
    if (layer->width != full_width || layer->height != full_height || layer->pixels == NULL) {
        if ((size_t)full_height > SIZE_MAX / sizeof(uint32_t) / (size_t)full_width) return;
        size_t needed = (size_t)full_width * (size_t)full_height;
        uint32_t *pixels = (uint32_t *)realloc(layer->pixels, needed * sizeof(uint32_t));
        if (!pixels) return;
        layer->pixels = pixels;
        layer->width = full_width;
        layer->height = full_height;
        layer->dirty = true;
    }
    layer->is_solid = false;
    snip_rect_t r = layer->dirty ? full : intersect_rect(dirty_rect, full);
    if (empty_rect(r)) return;
    size_t bytes = (size_t)(r.right - r.left) * sizeof(uint32_t);
    for (int32_t y = r.top; y < r.bottom; y++) {
        uint32_t *dst = layer->pixels + (size_t)y * (size_t)full_width + (size_t)r.left;
        const uint32_t *src = pixels_bgra + (size_t)y * (size_t)stride_pixels + (size_t)r.left;
        memcpy(dst, src, bytes);
    }
    layer->dirty_rect = empty_rect(layer->dirty_rect) ? r : union_rect(layer->dirty_rect, r);
}

/* Update a retained layer's screen box, opacity, and visibility. */
void win_layer_set_box(void *ctx,
                       snip_layer_handle_t handle,
                       snip_rect_t frame,
                       uint8_t opacity,
                       bool visible) {
    win_context_t *win = (win_context_t *)ctx;
    int32_t d = (int32_t)(handle >> 16) - 1;
    int32_t k = (int32_t)(handle & 0xFFFF);
    if (d < 0 || d >= win->display_count || k < 0 || k >= SNIP_LAYER_COUNT) return;

    win_layer_t *layer = &win->slots[d].layers[k];
    if (layer->opacity != opacity) layer->dirty = true;
    layer->frame = frame;
    layer->opacity = opacity;
    layer->visible = visible;
}

/* If the bands are already visible, publish the frozen frame, border
 * and magnifier together. Otherwise show the selection before readback. */
void win_preview_selection(win_display_slot_t *slot) {
    if (!win_scene_previewing(slot->scene)) {
        if (!win_scene_present(slot) || !win_scene_commit(slot->scene)) return;
        remember_layers(slot);
    }
    if (SetForegroundWindow(slot->overlay_hwnd)) SetFocus(slot->overlay_hwnd);
}

/* Present all updated retained layers across monitors. */
void win_layer_commit(void *ctx) {
    win_context_t *win = (win_context_t *)ctx;
    for (int32_t i = 0; i < win->display_count; i++) {
        win_display_slot_t *slot = &win->slots[i];
        if ((slot->probe && !win_finish_probe(slot)) || !present_display(slot)) {

            snip_core_cancel_capture();
            return;
        }
    }
    for (int i = 0; i < win->display_count; ++i) {
        if (win_scene_commit(win->slots[i].scene)) continue;
        /* A lost device can be shared by more than one output. */
        for (int j = 0; j < win->display_count; ++j) {
            win_display_slot_t *slot = &win->slots[j];
            if (!slot->scene) continue;
            if (!software_overlay(slot) || !present_display(slot)) {
                snip_core_cancel_capture();
                return;
            }
        }
        break;
    }
    if (!win->first_frame || win->display_count == 0) {
        if (win->picker_popup) show_picker(win);
        return;
    }
    win->first_frame = false;
    POINT pt = { 0 };
    GetCursorPos(&pt);
    HWND focus = win->slots[0].overlay_hwnd;
    /* Reveal the committed GPU targets together. GDI windows still need WM_PAINT. */
    bool batch = win->display_count > 1 && !IsWindowVisible(focus);
    for (int i = 0; batch && i < win->display_count; i++) batch = win->slots[i].scene != NULL;
    if (batch) {
        HDWP pos = BeginDeferWindowPos(win->display_count);
        for (int i = 0; pos && i < win->display_count; i++) {
            HWND hwnd = win->slots[i].overlay_hwnd;
            pos = DeferWindowPos(pos, hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                                 SWP_SHOWWINDOW | SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOMOVE | SWP_NOREDRAW);
        }
        batch = pos && EndDeferWindowPos(pos);
    }
    for (int32_t i = 0; i < win->display_count; i++) {
        win_display_slot_t *slot = &win->slots[i];
        if (PtInRect(&slot->monitor_rect, pt)) focus = slot->overlay_hwnd;
        HWND hwnd = slot->overlay_hwnd;
        if (batch || (slot->scene && IsWindowVisible(hwnd))) {
            ValidateRect(hwnd, NULL);
        } else if (slot->staged) {
            HDC dc = GetDC(hwnd);
            snip_rect_t full = {0, 0, slot->pixel_width, slot->pixel_height};
            bool ok = dc && present_rect(slot, dc, full) && GdiFlush();
            if (dc) ReleaseDC(hwnd, dc);
            if (ok) ValidateRect(hwnd, NULL);
            else RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW);
            if (!cloak(hwnd, FALSE)) {
                snip_core_cancel_capture();
                return;
            }
            slot->staged = false;
        } else {
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            UpdateWindow(hwnd);
        }
    }
    if (win->first.ready) win->first.painted = win_now_ms(ctx);
    close_shades(win);
    /* Read back while focus changes. Map on demand for the first pixel
     * outside the cached tile, for software painting, or for export. */
    for (int i = 0; i < win->display_count; ++i) win_queue_pixels(&win->slots[i]);
    if (GetFocus() != focus && SetForegroundWindow(focus)) SetFocus(focus);

    ScreenToClient(focus, &pt);
    SendMessageW(focus, WM_SETCURSOR, (WPARAM)focus, MAKELPARAM(HTCLIENT, WM_MOUSEMOVE));
    if (snip_core_picker_mode()) PostMessageW(focus, WM_MOUSEMOVE, 0, MAKELPARAM(pt.x, pt.y));
    if (win->first.ready) {
        win->first.focused = win_now_ms(ctx);
        win->last = win->first;
        win->first.ready = 0;
    }
}

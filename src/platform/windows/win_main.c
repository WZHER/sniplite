/*
 * win_main.c
 *
 * Windows daemon entrypoint, global hotkeys, and Win32 message loop.
 */

#define COBJMACROS
#include "win_platform.h"
#include "win_labels.h"
#include "win_cli.h"
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <stdio.h>
#include <string.h>

#define WM_TRAY_ICON (WM_APP + 10)
#define WM_MANUAL_LAUNCH (WM_APP + 11)
#define WM_CLIP_HISTORY (WM_APP + 12)
#define TIMER_UPDATE 34
#define TIMER_HOTKEY_RETRY 35
#define TIMER_HOTKEY_FOCUS 36
#define TIMER_PIN_ORDER 38

static win_context_t g_win_ctx;
static NOTIFYICONDATAW g_tray;
static snip_hotkey_t g_registered[SNIP_HOTKEY_COUNT];
static bool g_tray_visible;
static int g_autostart = -1;
static bool g_pin_top;
static HWINEVENTHOOK g_foreground_hook, g_size_hook;
static HWND g_watched;
static bool g_yielding, g_blocked, g_fullscreen;
static bool g_hotkeys_disabled;
static uint32_t g_unavailable;
static unsigned g_retry;

uint32_t win_system_language(void) {
    LANGID id = GetUserDefaultUILanguage();
    switch (PRIMARYLANGID(id)) {
        case LANG_CHINESE:
            return id == 0x0404 || id == 0x0c04 || id == 0x1404 || id == 0x7c04 ? 3 : 2;
        case LANG_JAPANESE: return 4;
        case LANG_KOREAN: return 5;
        case LANG_FRENCH: return 6;
        case LANG_GERMAN: return 7;
        case LANG_SPANISH: return 8;
        default: return 1;
    }
}

/* Update the effective language and system theme without changing the saved selection. */
void win_refresh_appearance(void) {
    DWORD light = 1, size = sizeof(light);
    RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                 L"AppsUseLightTheme", RRF_RT_REG_DWORD, NULL, &light, &size);
    snip_core_set_system(win_system_language(), light == 0);
}

/* Same packing as WM_HOTKEY lParam. A queued event may outlive its binding. */
static DWORD scroll_save;
static DWORD key_code(snip_hotkey_t key) {
    UINT mods = 0;
    if (key.modifiers & SNIP_MOD_CTRL) mods |= MOD_CONTROL;
    if (key.modifiers & SNIP_MOD_ALT) mods |= MOD_ALT;
    if (key.modifiers & SNIP_MOD_SHIFT) mods |= MOD_SHIFT;
    if (key.modifiers & SNIP_MOD_SUPER) mods |= MOD_WIN;
    return MAKELONG(mods, key.key);
}

static void tip_append(WCHAR *tip, const WCHAR *value) {
    int n = lstrlenW(tip);
    lstrcpynW(tip + n, value, ARRAYSIZE(g_tray.szTip) - n);
}

/* Suspending bindings for a capture never changes the tip. */
static void tray_tip(void) {
    if (!g_tray.hWnd || g_win_ctx.transient) return;
    WCHAR tip[ARRAYSIZE(g_tray.szTip)] = L"sniplite";
    win_label_t label;
    if (g_hotkeys_disabled) {
        tip_append(tip, L"\n");
        tip_append(tip, win_label(label, WL_DISABLE_HOTKEYS));
    } else {
        const int keys[] = {SNIP_HOTKEY_CAPTURE, SNIP_HOTKEY_PIN};
        for (unsigned i = 0; i < ARRAYSIZE(keys); ++i) {
            char key[32];
            WCHAR binding[32];
            snip_core_hotkey_label(keys[i], key);
            if (!key[0] || !win_wide(key, binding, ARRAYSIZE(binding))) continue;
            tip_append(tip, L"\n");
            tip_append(tip, win_label(label, i ? WL_PIN : WL_CAPTURE));
            tip_append(tip, L" ");
            tip_append(tip, binding);
            if (g_unavailable & (1u << keys[i])) {
                tip_append(tip, L" (");
                tip_append(tip, win_label(label, WL_REGISTRATION_FAILED));
                tip_append(tip, L")");
            }
        }
    }
    if (lstrcmpW(tip, g_tray.szTip) == 0) return;
    lstrcpyW(g_tray.szTip, tip);
    if (g_tray_visible) Shell_NotifyIconW(NIM_MODIFY, &g_tray);
}

static void sync_foreground_hook(void);

/* Release obsolete registrations first so swapping two keys never loses one. */
static bool sync_hotkeys(bool suspend) {
    suspend = suspend || g_hotkeys_disabled;
    /* A one-shot capture has no resident bindings. Its recording still owns
     * the temporary pause key until it finishes or yields to another app. */
    bool resident = !suspend && !g_win_ctx.transient;
    snip_hotkey_t wanted[SNIP_HOTKEY_COUNT] = {0};
    HWND hwnd = g_win_ctx.daemon_hwnd;
    if (g_retry) {
        KillTimer(hwnd, TIMER_HOTKEY_RETRY);
        g_retry = 0;
    }
    for (int i = 0; i < SNIP_HOTKEY_COUNT; i++) {
        if (resident) wanted[i] = snip_core_hotkey(i);
        if (scroll_save && key_code(wanted[i]) == scroll_save) wanted[i].key = 0;
        if (g_registered[i].key &&
            (wanted[i].key != g_registered[i].key || wanted[i].modifiers != g_registered[i].modifiers)) {
            UnregisterHotKey(hwnd, i + 1);
            g_registered[i].key = 0;
        }
    }
    win_record_sync_pause(!suspend && snip_core_record_pause_available(wanted));
    if (!resident) return false;
    bool busy = false;
    uint32_t failures = 0;
    for (int i = 0; i < SNIP_HOTKEY_COUNT; i++) {
        if (!wanted[i].key || g_registered[i].key) continue;
        UINT mods = LOWORD(key_code(wanted[i])) | MOD_NOREPEAT;
        if (RegisterHotKey(hwnd, i + 1, mods, wanted[i].key)) g_registered[i] = wanted[i];
        else {
            if (GetLastError() == ERROR_HOTKEY_ALREADY_REGISTERED) busy = true;
            failures |= 1u << i;
        }
    }
    snip_core_hotkey_errors(failures);
    if (g_unavailable != failures) {
        g_unavailable = failures;
        if (g_win_ctx.prefs_hwnd) InvalidateRect(g_win_ctx.prefs_hwnd, NULL, FALSE);
        sync_foreground_hook();
        tray_tip();
    }
    return busy;
}

/* Only the overlapping global command yields to a scrolling capture. */
DWORD win_long_save(HWND panel, bool enable) {
    DWORD code = enable ? key_code(snip_core_save_shortcut()) : 0;
    if (code == scroll_save) return code;
    if (scroll_save) UnregisterHotKey(panel, SNIP_LONG_SAVE);
    scroll_save = code;
    sync_hotkeys(g_yielding || snip_core_is_capturing());
    if (code && !RegisterHotKey(panel, SNIP_LONG_SAVE, MOD_NOREPEAT | LOWORD(code), HIWORD(code))) {
        scroll_save = 0;
        sync_hotkeys(g_yielding || snip_core_is_capturing());
    }
    return scroll_save;
}

static bool hotkeys_suspended(void) {
    return g_hotkeys_disabled || g_yielding ||
           snip_core_is_capturing() || snip_core_prefs_recording_key();
}

/* Another app may release a key just after startup or a focus change.
 * Retry briefly, reading the current bindings each time. */
static void sync_foreground_hotkeys(void) {
    static const UINT delays[] = {80, 200, 500, 1000};
    unsigned step = g_retry;
    if (sync_hotkeys(hotkeys_suspended()) && step < ARRAYSIZE(delays) &&
        SetTimer(g_win_ctx.daemon_hwnd, TIMER_HOTKEY_RETRY, delays[step], NULL))
        g_retry = step + 1;
}

unsigned win_cli_hotkeys(bool apply, bool *released) {
    *released = g_win_ctx.transient || hotkeys_suspended();
    if (apply) sync_foreground_hotkeys();
    if (*released) return 0;
    unsigned failed = 0;
    for (unsigned i = 0; i < SNIP_HOTKEY_COUNT; i++) {
        if (!g_registered[i].key) {
            snip_hotkey_t key = snip_core_hotkey(i);
            if (key.key && key_code(key) != scroll_save) failed |= 1u << i;
        }
    }
    return failed;
}

/* Match the visible client area, not the frame of a maximized desktop app. */
static bool fills_display(HWND window) {
    DWORD pid = 0, shell = 0;
    if (!window || !GetWindowThreadProcessId(window, &pid) || pid == GetCurrentProcessId()) return false;
    GetWindowThreadProcessId(GetShellWindow(), &shell);
    if (pid == shell || IsZoomed(window) || IsIconic(window) ||
        (GetWindowLongW(window, GWL_EXSTYLE) & WS_EX_TOOLWINDOW)) return false;
    RECT r;
    MONITORINFO info = { .cbSize = sizeof(info) };
    if (!GetClientRect(window, &r) ||
        !GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &info)) return false;
    MapWindowPoints(window, NULL, (POINT *)&r, 2);
    return r.left <= info.rcMonitor.left && r.top <= info.rcMonitor.top &&
           r.right >= info.rcMonitor.right && r.bottom >= info.rcMonitor.bottom;
}

WCHAR *win_process_name(DWORD pid, WCHAR path[MAX_PATH]) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return NULL;
    DWORD n = MAX_PATH;
    bool ok = QueryFullProcessImageNameW(process, 0, path, &n);
    CloseHandle(process);
    if (!ok) return NULL;
    WCHAR *slash = wcsrchr(path, L'\\');
    return slash ? slash + 1 : path;
}

/* The 1.x list contains executable names separated by vertical bars. Only
 * query a process on focus changes, never on each resize or capture. */
static bool app_listed(DWORD pid) {
    const char *apps = snip_core_block_apps();
    WCHAR list[1024], path[MAX_PATH];
    if (!*apps || !win_wide(apps, list, ARRAYSIZE(list))) return false;
    const WCHAR *name = win_process_name(pid, path);
    if (!name) return false;
    for (const WCHAR *p = list, *end; *p; p = *end ? end + 1 : end) {
        while (*p == L' ' || *p == L'\t') p++;
        for (end = p; *end && *end != L'|'; end++) {}
        int len = (int)(end - p);
        while (len && (p[len - 1] == L' ' || p[len - 1] == L'\t')) len--;
        if (len && CompareStringOrdinal(p, len, name, -1, TRUE) == CSTR_EQUAL) return true;
    }
    return false;
}

static void update_foreground(HWND activated);

/* A competing app may have released its key while we were idle. */
static void retry_unavailable(void) {
    if (g_unavailable && !g_retry && !hotkeys_suspended())
        sync_foreground_hotkeys();
}

/* An activation can arrive before GetForegroundWindow reflects it. */
static void CALLBACK on_foreground(HWINEVENTHOOK hook, DWORD event, HWND hwnd, LONG object,
                                   LONG child, DWORD thread, DWORD time) {
    (void)thread;
    (void)time;
    if (hook == g_foreground_hook) {
        if (g_win_ctx.pin_count) SetTimer(g_win_ctx.daemon_hwnd, TIMER_PIN_ORDER, 180, NULL);
        update_foreground(IsWindow(hwnd) ? hwnd : NULL);
        /* Restoring a window can activate a temporary foreground window
         * first. Recheck once after the activation messages settle. */
        if (!g_yielding && (g_fullscreen || *snip_core_block_apps()))
            SetTimer(g_win_ctx.daemon_hwnd, TIMER_HOTKEY_FOCUS, 80, NULL);
        retry_unavailable();
    } else if (hook == g_size_hook && event == EVENT_OBJECT_LOCATIONCHANGE &&
               hwnd == g_watched && object == OBJID_WINDOW && child == CHILDID_SELF) update_foreground(NULL);
}

static void update_foreground(HWND activated) {
    HWND next = activated ? activated : (g_foreground_hook ? GetForegroundWindow() : NULL);
    if (activated || next != g_watched) {
        if (g_size_hook) UnhookWinEvent(g_size_hook);
        g_size_hook = NULL;
        g_watched = next;
        DWORD pid = 0;
        DWORD tid = next ? GetWindowThreadProcessId(next, &pid) : 0;
        bool external = tid && pid != GetCurrentProcessId();
        g_blocked = external && app_listed(pid);
        if (external && !g_blocked && g_fullscreen) {
            g_size_hook = SetWinEventHook(EVENT_OBJECT_LOCATIONCHANGE, EVENT_OBJECT_LOCATIONCHANGE,
                                          NULL, on_foreground, pid, tid, WINEVENT_OUTOFCONTEXT);
        }
    }
    bool suspend = g_blocked || (g_fullscreen && fills_display(next));
    if (g_yielding != suspend) {
        g_yielding = suspend;
        /* A popup can take focus without an activation event. Check only
         * while yielding, when no hotkey can wake us to resume capture. */
        if (suspend) SetTimer(g_win_ctx.daemon_hwnd, TIMER_HOTKEY_FOCUS, 250, NULL);
        else KillTimer(g_win_ctx.daemon_hwnd, TIMER_HOTKEY_FOCUS);
        sync_foreground_hotkeys();
    }
}

static void sync_foreground_hook(void) {
    bool enabled = g_win_ctx.pin_count || g_fullscreen || *snip_core_block_apps() || (g_unavailable && !g_hotkeys_disabled);
    if (enabled && !g_foreground_hook) {
        g_foreground_hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND,
                                           NULL, on_foreground, 0, 0, WINEVENT_OUTOFCONTEXT);
    } else if (!enabled && g_foreground_hook) {
        UnhookWinEvent(g_foreground_hook);
        g_foreground_hook = NULL;
    }
}

void win_watch_pin_order(void) {
    sync_foreground_hook();
    if (g_win_ctx.pin_count) SetTimer(g_win_ctx.daemon_hwnd, TIMER_PIN_ORDER, 320, NULL);
    else KillTimer(g_win_ctx.daemon_hwnd, TIMER_PIN_ORDER);
}

static void watch_foreground(bool fullscreen) {
    g_fullscreen = fullscreen;
    sync_foreground_hook();
    update_foreground(g_foreground_hook ? GetForegroundWindow() : NULL);
}

/* Never consume a local editor shortcut as a global command during capture. */
void win_remember_app(void);
bool win_pin_capture_begin(void *ctx, snip_display_list_t *list);
bool win_pin_move_editor(void *ctx, int32_t dx, int32_t dy);
void win_pin_edit_end(void);
static bool capture_begin(void *ctx, snip_display_list_t *displays) {
    if (!win_long_active()) win_remember_app();
    if (!win_pin_capture_begin(ctx, displays)) return false;
    win_record_shortcuts(false);
    sync_hotkeys(true);
    return true;
}

static void capture_end(void *ctx) {
    /* The session is idle. Queue the next hotkey before returning focus to
     * another app, even if releasing a large desktop takes another frame. */
    sync_hotkeys(g_yielding);
    win_record_shortcuts(true);
    win_capture_end(ctx);
    win_pin_edit_end();
}

/* 1.x created a Startup shortcut. Honor it on upgrades, and never delete
 * a shortcut or a Run value belonging to another copy of sniplite. */
static bool startup_link(WCHAR *file) {
    if (FAILED(SHGetFolderPathW(NULL, CSIDL_STARTUP, NULL, SHGFP_TYPE_CURRENT, file)) ||
        (size_t)lstrlenW(file) + ARRAYSIZE(L"\\sniplite.lnk") > MAX_PATH) return false;
    lstrcatW(file, L"\\sniplite.lnk");
    return true;
}

static bool startup_launch(void) {
    STARTUPINFOW si;
    WCHAR file[MAX_PATH];
    GetStartupInfoW(&si);
    return (si.dwFlags & STARTF_TITLEISLINKNAME) && si.lpTitle && startup_link(file) &&
           !lstrcmpiW(file, si.lpTitle);
}

static bool our_shortcut(const WCHAR *file, const WCHAR *app) {
    if (GetFileAttributesW(file) == INVALID_FILE_ATTRIBUTES) return false;
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    IShellLinkW *link;
    IPersistFile *persist;
    WCHAR target[MAX_PATH] = {0};
    if (SUCCEEDED(CoCreateInstance(&CLSID_ShellLink, NULL, CLSCTX_INPROC_SERVER,
                                   &IID_IShellLinkW, (void **)&link))) {
        if (SUCCEEDED(IShellLinkW_QueryInterface(link, &IID_IPersistFile, (void **)&persist))) {
            if (SUCCEEDED(IPersistFile_Load(persist, file, STGM_READ)))
                IShellLinkW_GetPath(link, target, MAX_PATH, NULL, SLGP_RAWPATH);
            IPersistFile_Release(persist);
        }
        IShellLinkW_Release(link);
    }
    if (SUCCEEDED(hr)) CoUninitialize();
    return !lstrcmpiW(target, app);
}

/* A negative request only queries the OS, including a pre-release Run entry. */
static bool autostart(int request) {
    const WCHAR *path = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
    const WCHAR *keys[] = {L"sniplite", L"sniplite-next"};
    WCHAR link[MAX_PATH], command[MAX_PATH + 20] = L"\"", actual[MAX_PATH + 20];
    DWORD n = GetModuleFileNameW(NULL, command + 1, MAX_PATH);
    if (!n || n >= MAX_PATH) return false;
    bool enabled = startup_link(link) && our_shortcut(link, command + 1);
    lstrcpyW(command + 1 + n, L"\" --login");
    if (enabled && !request && !DeleteFileW(link)) return false;
    bool free_key = false;
    for (size_t i = 0; i < ARRAYSIZE(keys); ++i) {
        DWORD size = sizeof(actual);
        LONG status = RegGetValueW(HKEY_CURRENT_USER, path, keys[i], RRF_RT_REG_SZ, NULL, actual, &size);
        if (!i) free_key = status == ERROR_FILE_NOT_FOUND;
        if (status != ERROR_SUCCESS || lstrcmpiW(actual, command)) continue;
        enabled = true;
        if (!request && RegDeleteKeyValueW(HKEY_CURRENT_USER, path, keys[i]) != ERROR_SUCCESS) return false;
    }
    if (request < 0) return enabled;
    if (!request || enabled) return true;
    return free_key && RegSetKeyValueW(HKEY_CURRENT_USER, path, keys[0], REG_SZ,
                        command, (lstrlenW(command) + 1) * sizeof(WCHAR)) == ERROR_SUCCESS;
}


// A configured output directory needs no shell lookup. Preferences can
// always clear it, so resolve the fallback before the first settings edit.
static void load_default_folder(void) {
    static bool loaded;
    if (loaded) return;
    wchar_t pictures[MAX_PATH];
    char utf8[MAX_PATH * 3];
    if (SUCCEEDED(SHGetFolderPathW(NULL, CSIDL_DESKTOPDIRECTORY, NULL, SHGFP_TYPE_CURRENT, pictures)) &&
        win_utf8(pictures, utf8, sizeof(utf8))) {
        snip_core_set_pictures(utf8);
        loaded = true;
    }
}

// Reading a Startup shortcut can load the shell and COM. It is a system
// setting, independent of the INI and only editable in Preferences.
static void show_settings(void *ctx) {
    if (g_autostart < 0) {
        load_default_folder();
        g_autostart = autostart(-1);
        snip_core_sync_autostart(g_autostart);
    }
    win_settings_show(ctx);
}

void win_tray_update(const char *tag) {
    static WCHAR shown[24];
    WCHAR version[24];
    if (!g_tray_visible || !tag || !MultiByteToWideChar(CP_UTF8, 0, tag, -1, version, ARRAYSIZE(version)) ||
        !lstrcmpW(shown, version)) return;
    NOTIFYICONDATAW notice = g_tray;
    notice.uFlags = NIF_INFO | NIF_SHOWTIP;
    notice.dwInfoFlags = NIIF_INFO;
    win_label_t label;
    lstrcpynW(notice.szInfoTitle, win_label(label, WL_SNIPLITE_UPDATE), ARRAYSIZE(notice.szInfoTitle));
    wsprintfW(notice.szInfo, win_label(label, WL_S_IS_OUT_CLICK_TO_UPDATE), version);
    if (Shell_NotifyIconW(NIM_MODIFY, &notice)) lstrcpyW(shown, version);
}

/* Explorer forgets the callback version whenever the icon is removed. */
static void tray_add(void) {
    if (!g_tray.hIcon) {
        int icon_size = GetSystemMetricsForDpi(SM_CXSMICON, GetDpiForSystem());
        g_tray.hIcon = LoadImageW(g_win_ctx.instance, MAKEINTRESOURCEW(1), IMAGE_ICON, icon_size, icon_size, LR_SHARED);
        if (!g_tray.hIcon) g_tray.hIcon = LoadIconW(NULL, IDI_APPLICATION);
    }
    if (!Shell_NotifyIconW(NIM_ADD, &g_tray)) return;
    g_tray_visible = true;
    g_tray.uVersion = NOTIFYICON_VERSION_4;
    if (!Shell_NotifyIconW(NIM_SETVERSION, &g_tray)) g_tray.uVersion = 0;
}

void win_tray_restore(void) {
    if (g_tray.hWnd && !g_win_ctx.transient && snip_core_settings().show_tray) tray_add();
}

void win_pin_set_top(win_context_t *win, bool top);
bool win_pin_hotkey(win_context_t *win, snip_hotkey_t key);
void win_clip_record(void);
void win_apply_preferences(void) {
    snip_settings_t prefs = snip_core_settings();
    win_cli_capture_mode(!prefs.capture_gdi);
    win_record_set_border(prefs.rec_border);
    if (g_autostart >= 0 && prefs.autostart != g_autostart) {
        if (autostart(prefs.autostart)) g_autostart = prefs.autostart;
        else snip_core_set_autostart(g_autostart);
    }
    if (prefs.pin_top != g_pin_top) {
        g_pin_top = prefs.pin_top;
        win_pin_set_top(&g_win_ctx, g_pin_top);
    }
    if (g_win_ctx.transient) return;
    static bool scheduled;
    if (snip_update_auto() != scheduled) {
        scheduled = !scheduled;
        if (scheduled) SetTimer(g_win_ctx.daemon_hwnd, TIMER_UPDATE, 15000, NULL);
        else KillTimer(g_win_ctx.daemon_hwnd, TIMER_UPDATE);
    }
    watch_foreground(prefs.yield_fullscreen);
    sync_foreground_hotkeys();
    tray_tip();
    if (prefs.show_tray != g_tray_visible) {
        if (prefs.show_tray) tray_add();
        else if (Shell_NotifyIconW(NIM_DELETE, &g_tray)) g_tray_visible = false;
    }
}

/* Exit the Win32 message loop cleanly. */
static void win_request_quit(void *ctx) {
    (void)ctx;
    PostQuitMessage(0);
}

/* DWM excludes the invisible resize border. Limit a partially hidden window
 * to the visible desktop before passing physical pixels to the core. */
static bool win_quick_save(bool window_only) {
    RECT box;
    if (window_only) {
        if (!win_foreground_bounds(g_win_ctx.prefs_hwnd, &box)) return false;
        RECT desktop = {GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN)};
        desktop.right = desktop.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
        desktop.bottom = desktop.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
        if (!IntersectRect(&box, &box, &desktop)) return false;
    } else {
        POINT pt;
        MONITORINFO info = { .cbSize = sizeof(info) };
        if (!GetCursorPos(&pt) || !GetMonitorInfoW(MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST), &info)) return false;
        box = info.rcMonitor;
    }
    return snip_core_quick_save_area((snip_rect_t){box.left, box.top, box.right, box.bottom});
}

enum {
    TM_CAPTURE = 1, TM_PREFS, TM_QUIT, TM_PICKER, TM_PIN, TM_TOGGLE, TM_RECORD,
    TM_PAUSE, TM_STOP, TM_CLOSE_PINS, TM_GIF, TM_KEYS, TM_DISABLE
};

#define TIMER_MENU_CAPTURE 1
#define TIMER_TOOLTIP 2

static void win_nudge_cursor(void *ctx, int32_t display, int32_t dx, int32_t dy) {
    (void)ctx; (void)display;
    POINT p;
    if (GetCursorPos(&p)) SetCursorPos(p.x + dx, p.y + dy);
}

static void win_tooltip_timer(void *ctx, uint32_t delay_ms) {
    HWND hwnd = ((win_context_t *)ctx)->daemon_hwnd;
    if (delay_ms) SetTimer(hwnd, TIMER_TOOLTIP, delay_ms, NULL);
    else KillTimer(hwnd, TIMER_TOOLTIP);
}

static void tray_item(HMENU menu, UINT id, unsigned label_id, int slot, bool enabled) {
    win_label_t text;
    const wchar_t *title = win_label(text, label_id);
    wchar_t label[128];
    char binding[32];
    if (slot >= 0 && !g_hotkeys_disabled && !(g_unavailable & (1u << slot))) {
        snip_core_hotkey_label((uint32_t)slot, binding);
        if (binding[0]) {
            lstrcpynW(label, title, 96);
            int n = lstrlenW(label);
            label[n++] = '\t';
            if (win_wide(binding, label + n, 32)) title = label;
        }
    }
    AppendMenuW(menu, MF_STRING | (enabled ? 0 : MF_GRAYED), id, title);
}

static void tray_menu(HWND hwnd, WPARAM position) {
    POINT pt = {(short)LOWORD(position), (short)HIWORD(position)};
    if (!g_tray.uVersion || (pt.x == -1 && pt.y == -1)) {
        NOTIFYICONIDENTIFIER id = {.cbSize = sizeof(id), .hWnd = hwnd, .uID = g_tray.uID};
        RECT r;
        if (g_tray.uVersion && SUCCEEDED(Shell_NotifyIconGetRect(&id, &r))) {
            pt.x = (r.left + r.right) / 2;
            pt.y = (r.top + r.bottom) / 2;
        } else if (!GetCursorPos(&pt)) return;
    }
    HMENU menu = CreatePopupMenu();
    if (!menu) return;
    int rec = win_record_state();
    bool idle = !win_long_active();
    tray_item(menu, TM_CAPTURE, WL_CAPTURE, SNIP_HOTKEY_CAPTURE, idle);
    tray_item(menu, TM_PIN, WL_PIN_CLIPBOARD, SNIP_HOTKEY_PIN, true);
    tray_item(menu, TM_PICKER, WL_COLOR_PICKER, SNIP_HOTKEY_PICKER, idle);
    tray_item(menu, TM_GIF, WL_RECORD_GIF, -1, idle && !rec);
    tray_item(menu, TM_RECORD, WL_RECORD_SCREEN, SNIP_HOTKEY_RECORD, idle && !rec);
    if (rec > 0) {
        win_append_menu(menu, MF_STRING, TM_PAUSE, rec == 2 ? WL_RESUME_RECORDING : WL_PAUSE_RECORDING);
        win_append_menu(menu, MF_STRING, TM_STOP, WL_STOP_RECORDING);
    }
    HMENU pins = g_win_ctx.pin_count ? CreatePopupMenu() : NULL;
    if (pins) {
        unsigned toggle = g_win_ctx.pins_hidden ? WL_SHOW_ALL_PINS : WL_HIDE_ALL_PINS;
        tray_item(pins, TM_TOGGLE, toggle, SNIP_HOTKEY_TOGGLE, true);
        win_append_menu(pins, MF_STRING, TM_CLOSE_PINS, WL_CLOSE_ALL_PINS);
        if (!win_append_menu(menu, MF_POPUP, (UINT_PTR)pins, WL_PINS)) DestroyMenu(pins);
    }
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    win_append_menu(menu, MF_STRING, TM_PREFS, WL_PREFERENCES);
    win_append_menu(menu, MF_STRING, TM_KEYS, WL_KEYBOARD_SHORTCUTS);
    win_append_menu(menu, MF_STRING | (g_hotkeys_disabled ? MF_CHECKED : 0), TM_DISABLE, WL_DISABLE_HOTKEYS);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    win_append_menu(menu, MF_STRING, TM_QUIT, WL_QUIT);
    SetMenuDefaultItem(menu, TM_CAPTURE, FALSE);
    SetForegroundWindow(hwnd);
    UINT align = GetSystemMetrics(SM_MENUDROPALIGNMENT) ? TPM_RIGHTALIGN : TPM_LEFTALIGN;
    int cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | align,
                             pt.x, pt.y, 0, hwnd, NULL);
    PostMessageW(hwnd, WM_NULL, 0, 0);
    DestroyMenu(menu);
    switch (cmd) {
        case TM_CAPTURE: SetTimer(hwnd, TIMER_MENU_CAPTURE, 200, NULL); break;
        case TM_PIN: if (!win_pin_open(&g_win_ctx, NULL, NULL)) MessageBeep(MB_ICONWARNING); break;
        case TM_PICKER: snip_core_on_action(SNIP_ACTION_COLOR_PICK); break;
        case TM_GIF: if (!win_record_state()) snip_core_capture_gif(); break;
        case TM_RECORD: if (!win_record_state()) snip_core_on_hotkey(SNIP_HOTKEY_RECORD); break;
        case TM_PAUSE:
            if (rec == win_record_state()) win_record_command(false);
            break;
        case TM_STOP: win_record_command(true); break;
        case TM_TOGGLE: snip_core_on_action(SNIP_ACTION_TOGGLE_PINS); break;
        case TM_CLOSE_PINS:
            win_pin_close_all(&g_win_ctx);
            break;
        case TM_KEYS:
        case TM_PREFS:
            if (cmd == TM_KEYS) snip_core_prefs_set_page(6);
            snip_core_on_action(SNIP_ACTION_OPEN_SETTINGS);
            break;
        case TM_DISABLE:
            g_hotkeys_disabled = !g_hotkeys_disabled;
            sync_foreground_hook();
            sync_hotkeys(g_yielding || snip_core_is_capturing());
            tray_tip();
            break;
        case TM_QUIT: snip_core_on_action(SNIP_ACTION_QUIT); break;
    }
}

static void tray_capture(HWND hwnd) {
    KillTimer(hwnd, TIMER_MENU_CAPTURE);
    if (!snip_core_is_capturing()) snip_core_on_action(SNIP_ACTION_CAPTURE);
}

/* Hidden daemon window receiving global hotkeys and tray commands. */
static LRESULT CALLBACK daemon_wnd_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    if (msg == WM_UPDATE_READY) {
        win_update_finish(&g_win_ctx);
        return 0;
    }
    if (msg == WM_CLIPBOARDUPDATE) {
        // Never open the clipboard from this notification; defer it.
        PostMessage(hwnd, WM_CLIP_HISTORY, 0, 0);
        return 0;
    }
    if (msg == WM_CLIP_HISTORY) {
        win_clip_record();
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_PIN_ORDER) {
        KillTimer(hwnd, TIMER_PIN_ORDER);
        win_pin_restore_order(&g_win_ctx);
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_HOTKEY_FOCUS) {
        if (!g_yielding) KillTimer(hwnd, TIMER_HOTKEY_FOCUS);
        if (GetForegroundWindow() != g_watched) update_foreground(NULL);
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_LAUNCH) {
        PostQuitMessage(0);
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_HOTKEY_RETRY) {
        if (g_retry) update_foreground(NULL);
        if (g_retry) sync_foreground_hotkeys();
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_UPDATE) {
        if (snip_update_auto()) {
            SetTimer(hwnd, TIMER_UPDATE, 86400000, NULL);
            win_update_start(&g_win_ctx, WIN_UPDATE_AUTO);
        }
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_TOOLTIP) {
        KillTimer(hwnd, TIMER_TOOLTIP);
        snip_core_show_tooltip();
        return 0;
    }
    if (msg == WM_COPYDATA) return win_cli_receive(&g_win_ctx, (HWND)wparam, (const COPYDATASTRUCT *)lparam);
    if (msg == WM_CLOSE) {
        if (!g_win_ctx.pin_count && !win_ocr_visible() && !g_win_ctx.ocr_job && !g_win_ctx.ocr_downloading &&
            !IsWindowVisible(g_win_ctx.prefs_hwnd) && !snip_core_is_capturing() && !win_record_state() && !win_long_active())
            PostQuitMessage(0);
        return 0;
    }
    if (msg == WM_OCR_INSTALLED) {
        win_ocr_refresh(&g_win_ctx);
        sync_hotkeys(g_yielding || snip_core_is_capturing());
        return 0;
    }
    if (msg == WM_OCR_READY) {
        win_ocr_complete(&g_win_ctx);
        return 0;
    }
    if (msg == WM_TIMER && wparam == TIMER_MENU_CAPTURE) {
        tray_capture(hwnd);
        return 0;
    }
    if (msg == WM_MANUAL_LAUNCH) {
        bool capture = (wparam || snip_core_settings().open_capture) && !lparam;
        if (!snip_core_is_capturing()) snip_core_on_action(capture ? SNIP_ACTION_CAPTURE : SNIP_ACTION_OPEN_SETTINGS);
        return 0;
    }
    if (msg == WM_HOTKEY) {
        if (wparam < 1 || wparam > SNIP_HOTKEY_COUNT || snip_core_is_capturing()) return 0;
        if (g_foreground_hook) update_foreground(NULL);
        if (g_yielding) return 0;
        uint32_t slot = (uint32_t)wparam - 1;
        if (!g_registered[slot].key || key_code(g_registered[slot]) != (DWORD)lparam || win_pin_hotkey(&g_win_ctx, g_registered[slot])) return 0;
        /* The recording shortcut stops an active recording, so a hidden
         * recording toolbar still leaves a direct way to finish. */
        if (slot == SNIP_HOTKEY_RECORD && win_record_state() > 0) win_record_command(true);
        else if (slot != SNIP_HOTKEY_RECORD || !win_record_state()) snip_core_on_hotkey(slot);
        if (slot == SNIP_HOTKEY_OCR || slot == SNIP_HOTKEY_OCR_COPY) win_ocr_prepare(&g_win_ctx);
        if (slot == SNIP_HOTKEY_PIN) win_pin_open(&g_win_ctx, NULL, NULL);
        else if ((slot == SNIP_HOTKEY_QUICK || slot == SNIP_HOTKEY_WINDOW) &&
                 !win_quick_save(slot == SNIP_HOTKEY_WINDOW)) MessageBeep(MB_ICONWARNING);
        return 0;
    }
    if (msg == WM_TRAY_ICON) {
        bool v4 = g_tray.uVersion != 0;
        if (!g_tray_visible || (v4 ? HIWORD(lparam) : wparam) != g_tray.uID) return 0;
        UINT event = LOWORD(lparam);
        /* Version 4 also delivers button-up. Act on the selection only once. */
        if (event == WM_MOUSEMOVE) retry_unavailable();
        else if (v4 ? event == NIN_SELECT || event == NIN_KEYSELECT : event == WM_LBUTTONUP)
            tray_capture(hwnd);
        else if (v4 ? event == WM_CONTEXTMENU : event == WM_RBUTTONUP)
            tray_menu(hwnd, wparam);
        else if (event == NIN_BALLOONUSERCLICK && !snip_core_is_capturing()) {
            snip_core_prefs_set_page(8);
            snip_core_on_action(SNIP_ACTION_OPEN_SETTINGS);
        }
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

/* Populate the platform vtable, register hotkeys, and enter the message loop. */
int WINAPI WinMain(HINSTANCE instance, HINSTANCE prev, LPSTR cmdline, int show) {
    (void)prev;
    (void)show;

    if (cmdline && !strncmp(cmdline, "--ocr-worker=", 13)) return win_ocr_child(cmdline + 13);
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    bool once = false, login;
    if (cmdline && *cmdline) {
        int status;
        if (!win_cli_dispatch(&g_win_ctx, &once, &status)) return status;
        login = !once;
    } else login = startup_launch();
    bool shift = !login && GetAsyncKeyState(VK_SHIFT) < 0;
    HANDLE single_mutex = CreateMutexW(NULL, TRUE, L"Local\\sniplite-next.daemon");
    if (single_mutex != NULL && GetLastError() == ERROR_ALREADY_EXISTS) {
        if (!login) {
            HWND daemon = win_cli_find(true);
            DWORD pid;
            if (daemon && GetWindowThreadProcessId(daemon, &pid)) {
                AllowSetForegroundWindow(pid);
                PostMessageW(daemon, WM_MANUAL_LAUNCH, once, shift);
            }
        }
        CloseHandle(single_mutex);
        return 0;
    }

    g_win_ctx.instance = instance;
    QueryPerformanceFrequency(&g_win_ctx.qpc_freq);

    win_overlay_register_class(instance);

    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = daemon_wnd_proc;
    wc.hInstance = instance;
    wc.lpszClassName = L"sniplite_next.daemon";
    RegisterClassExW(&wc);

    g_win_ctx.daemon_hwnd = CreateWindowExW(
        0, wc.lpszClassName, L"sniplite", 0,
        0, 0, 0, 0, HWND_MESSAGE, NULL, instance, NULL);
    AddClipboardFormatListener(g_win_ctx.daemon_hwnd);

    snip_platform_t plat;
    memset(&plat, 0, sizeof(plat));
    plat.context = &g_win_ctx;
    plat.now_ms = win_now_ms;
    plat.capture_begin = capture_begin;
    plat.capture_map_cpu = win_capture_map_cpu;
    plat.capture_read = win_capture_read;
    plat.capture_end = capture_end;
    plat.snap_query_async = win_snap_query_async;
    plat.layer_get = win_layer_get;
    plat.layer_bind_texture = win_layer_bind_texture;
    plat.layer_set_solid = win_layer_set_solid;
    plat.layer_upload_dirty = win_layer_upload_dirty;
    plat.layer_set_box = win_layer_set_box;
    plat.layer_commit = win_layer_commit;
    plat.text_measure = win_text_measure;
    plat.text_rasterize = win_text_rasterize;
    plat.text_rasterize_bgra = win_text_rasterize_bgra;
    plat.ime_set_caret = win_ime_set_caret;
    plat.list_fonts = win_list_fonts;
    plat.clipboard_write_image = win_clipboard_write_image;
    plat.clipboard_write_text = win_clipboard_write_text;
    plat.image_save_file = win_image_save_file;
    plat.image_save_dialog = win_image_save_dialog;
    plat.save_panel = win_save_panel;
    plat.pin_create = win_pin_create;
    plat.pin_toggle_all = win_pin_toggle_all;
    plat.pin_move_editor = win_pin_move_editor;
    plat.settings_show = show_settings;
    plat.config_path = win_config_path;
    plat.config_read = snip_config_read;
    plat.config_replace = snip_config_replace;
    plat.request_quit = win_request_quit;
    plat.ocr_recognize_async = win_ocr_recognize_async;
    plat.ocr_show_result = win_ocr_show_result;
    plat.ocr_panel = win_ocr_panel;
    plat.long_capture_start = win_long_capture_start;
    plat.record_start = win_record_start;
    plat.record_state = win_record_state;
    plat.choose_color = win_choose_color;
    plat.confirm_exit = win_confirm_exit;
    plat.hdr_output = win_hdr_output;
    plat.picker_sample = win_picker_sample;
    plat.tooltip_timer = win_tooltip_timer;
    plat.nudge_cursor = win_nudge_cursor;

    if (!snip_core_init(&plat)) {
        return 1;
    }

    win_ocr_refresh(&g_win_ctx);
    win_refresh_appearance();
    if (!*snip_core_output_dir(false)) load_default_folder();
    g_tray.cbSize = sizeof(g_tray);
    g_tray.hWnd = g_win_ctx.daemon_hwnd;
    g_tray.uID = 1;
    g_tray.uFlags = NIF_MESSAGE | NIF_TIP | NIF_ICON | NIF_SHOWTIP;
    g_tray.uCallbackMessage = WM_TRAY_ICON;
    snip_settings_t prefs = snip_core_settings();
    // A manual capture lives until its last result closes. A login start
    // always stays in the tray, including with capture-on-launch enabled.
    bool manual = !login && (once || prefs.open_capture);
    if (manual) g_win_ctx.transient = true;
    win_apply_preferences();
    if (!g_win_ctx.transient) win_overlay_prepare(instance);
    if (manual) snip_core_on_action(shift ? SNIP_ACTION_OPEN_SETTINGS : SNIP_ACTION_CAPTURE);
    else if (g_win_ctx.transient) SetTimer(g_win_ctx.daemon_hwnd, TIMER_LAUNCH, 15000, NULL);

    MSG msg;
    while (!win_cli_finished(&g_win_ctx) && GetMessageW(&msg, NULL, 0, 0) > 0) {
        if (win_ocr_key(&msg)) continue;
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g_tray_visible) Shell_NotifyIconW(NIM_DELETE, &g_tray);
    if (g_foreground_hook) UnhookWinEvent(g_foreground_hook);
    if (g_size_hook) UnhookWinEvent(g_size_hook);
    sync_hotkeys(true);
    if (!g_win_ctx.ocr_job) win_ocr_stop();
    win_record_shutdown();
    win_long_cancel();
    snip_core_shutdown();
    win_text_reset();
    win_capture_shutdown();
    if (single_mutex != NULL) {
        CloseHandle(single_mutex);
    }
    win_update_resume();
    return 0;
}

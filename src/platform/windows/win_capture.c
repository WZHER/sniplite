/*
 * win_capture.c
 *
 * Multi-monitor DXGI/GDI desktop capture and DWM extended-frame window snapping.
 */

#include "win_media.h"
#include <assert.h>
#include <dwmapi.h>
#include <stdlib.h>
#include <string.h>
#include <uiautomationclient.h>

static void cancel_snap(win_context_t *win);
static void CALLBACK collect_windows(PTP_CALLBACK_INSTANCE instance, void *ctx, PTP_WORK work);
static snip_rect_t first_snap(win_context_t *win, RECT m, POINT pt);

/* A warmed device holds no desktop frame. Duplication exists only during capture. */
typedef struct {
    HMONITOR monitor;
    IDXGIOutput1 *output;
    ID3D11Device *device;
    LUID adapter;
    bool use_gdi;
    struct win_present *present;
} gpu_output_t;

static struct {
    SRWLOCK lock;
    PTP_WORK worker;
    LONG enabled, reset;
    bool pending; /* UI thread only, while a screenshot owns the outputs. */
    HMODULE dxgi, d3d;
    IDXGIFactory1 *factory;
    gpu_output_t outputs[SNIP_MAX_DISPLAYS];
    int32_t count;
} gpu;

static const GUID kFactory1 = { 0x770aae78, 0xf26f, 0x4dba, { 0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87 } };
static const GUID kOutput1 = { 0x00cddea8, 0x939b, 0x4b83, { 0xa3, 0x40, 0xa6, 0x85, 0x22, 0x66, 0x66, 0xcc } };
static const GUID kTexture2D = { 0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c } };
static const GUID kDevice3 = { 0x6007896c, 0x3244, 0x4afd, { 0xbf, 0x18, 0xa6, 0xd3, 0xbe, 0xda, 0x50, 0x23 } };

static void release_outputs(gpu_output_t *outputs, int count) {
    while (count > 0) {
        gpu_output_t *item = &outputs[--count];
        win_present_release(item->present);
        IDXGIOutput1_Release(item->output);
        ID3D11Device_Release(item->device);
    }
}

static void release_gpu(void) {
    release_outputs(gpu.outputs, gpu.count);
    gpu.count = 0;
    if (gpu.factory) IDXGIFactory1_Release(gpu.factory);
    if (gpu.d3d) FreeLibrary(gpu.d3d);
    if (gpu.dxgi) FreeLibrary(gpu.dxgi);
    gpu.factory = NULL;
    gpu.d3d = gpu.dxgi = NULL;
}

/* One hardware device per adapter, shared across attached displays. */
static void build_gpu(const gpu_output_t *previous, int count) {
    if (!gpu.dxgi) gpu.dxgi = LoadLibraryExW(L"dxgi.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!gpu.d3d) gpu.d3d = LoadLibraryExW(L"d3d11.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!gpu.dxgi || !gpu.d3d) return;
    HRESULT (WINAPI *create_factory)(REFIID, void **) = (void *)GetProcAddress(gpu.dxgi, "CreateDXGIFactory1");
    PFN_D3D11_CREATE_DEVICE create_device = (void *)GetProcAddress(gpu.d3d, "D3D11CreateDevice");
    if (!create_factory || !create_device || FAILED(create_factory(&kFactory1, (void **)&gpu.factory))) return;

    for (UINT ai = 0; gpu.count < SNIP_MAX_DISPLAYS; ai++) {
        IDXGIAdapter1 *adapter = NULL;
        if (FAILED(IDXGIFactory1_EnumAdapters1(gpu.factory, ai, &adapter))) break;
        ID3D11Device *device = NULL;
        struct win_present *present = NULL;
        DXGI_ADAPTER_DESC1 info;
        bool hardware = SUCCEEDED(IDXGIAdapter1_GetDesc1(adapter, &info)) && !(info.Flags & DXGI_ADAPTER_FLAG_SOFTWARE);
        for (UINT oi = 0; hardware && gpu.count < SNIP_MAX_DISPLAYS; oi++) {
            IDXGIOutput *output = NULL;
            if (FAILED(IDXGIAdapter1_EnumOutputs(adapter, oi, &output))) break;
            DXGI_OUTPUT_DESC desc;
            if (SUCCEEDED(IDXGIOutput_GetDesc(output, &desc)) && desc.AttachedToDesktop) {
                /* A display event invalidates the output list, often leaving
                 * the adapter and its composition device intact. */
                for (int i = 0; !device && i < count; ++i) {
                    const gpu_output_t *old = &previous[i];
                    if (!old->present || memcmp(&old->adapter, &info.AdapterLuid, sizeof(LUID)) ||
                        FAILED(ID3D11Device_GetDeviceRemovedReason(old->device))) continue;
                    device = old->device;
                    ID3D11Device_AddRef(device);
                    present = win_present_ref(old->present);
                }
                if (!device) {
                    create_device((IDXGIAdapter *)adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                                  NULL, 0, D3D11_SDK_VERSION, &device, NULL, NULL);
                }
                gpu_output_t *item = &gpu.outputs[gpu.count];
                if (device && SUCCEEDED(IDXGIOutput_QueryInterface(output, &kOutput1, (void **)&item->output))) {
                    item->adapter = info.AdapterLuid;
                    item->monitor = desc.Monitor;
                    item->device = device;
                    if (!present) present = win_present_open(device);
                    item->present = win_present_ref(present);
                    item->use_gdi = false;
                    ID3D11Device_AddRef(device);
                    gpu.count++;
                }
            }
            IDXGIOutput_Release(output);
        }
        win_present_release(present);
        if (device) ID3D11Device_Release(device);
        IDXGIAdapter1_Release(adapter);
    }
}

/* Never make a hotkey wait for the graphics driver to initialize. */
static void CALLBACK prepare_gpu(PTP_CALLBACK_INSTANCE instance, void *context, PTP_WORK work) {
    (void)instance;
    (void)context;
    (void)work;
    AcquireSRWLockExclusive(&gpu.lock);
    bool reset = InterlockedExchange(&gpu.reset, FALSE);
    if (InterlockedCompareExchange(&gpu.enabled, 0, 0)) {
        /* A second notification can be queued before the first finishes. */
        if (!reset && gpu.factory && IDXGIFactory1_IsCurrent(gpu.factory)) {
            ReleaseSRWLockExclusive(&gpu.lock);
            return;
        }
        gpu_output_t previous[SNIP_MAX_DISPLAYS];
        int count = gpu.count;
        memcpy(previous, gpu.outputs, count * sizeof(*previous));
        gpu.count = 0;
        if (gpu.factory) IDXGIFactory1_Release(gpu.factory);
        gpu.factory = NULL;
        build_gpu(previous, reset ? 0 : count);
        release_outputs(previous, count);
        if (!gpu.count) release_gpu();
    } else release_gpu();
    ReleaseSRWLockExclusive(&gpu.lock);
}

static void request_gpu(bool reset) {
    if (!gpu.worker) return;
    if (reset) InterlockedExchange(&gpu.reset, TRUE);
    SubmitThreadpoolWork(gpu.worker);
}

void win_capture_set_fast(bool fast) {
    if (InterlockedExchange(&gpu.enabled, fast) == (LONG)fast) return;
    if (!gpu.worker) gpu.worker = CreateThreadpoolWork(prepare_gpu, NULL, NULL);
    request_gpu(true);
}

void win_capture_changed(void) {
    if (!gpu.enabled) return;
    if (snip_core_is_capturing()) gpu.pending = true;
    else request_gpu(false);
}

const char *win_capture_backend(void) {
    if (!InterlockedCompareExchange(&gpu.enabled, 0, 0)) return "gdi";
    if (!TryAcquireSRWLockShared(&gpu.lock)) return "starting";
    bool ready = gpu.count > 0;
    ReleaseSRWLockShared(&gpu.lock);
    return ready ? "dxgi" : "gdi";
}

void win_capture_shutdown(void) {
    if (gpu.worker) {
        WaitForThreadpoolWorkCallbacks(gpu.worker, TRUE);
        CloseThreadpoolWork(gpu.worker);
        gpu.worker = NULL;
    }
    release_gpu();
}

/* Only GDI and the tone-mapped HDR preview need a separate bitmap. */
static bool ensure_bitmap(win_display_slot_t *slot) {
    if (!slot->screen_dib) {
        slot->screen_stride = slot->pixel_width;
        slot->screen_dib = win_bitmap(slot->pixel_width, slot->pixel_height, &slot->screen_pixels);
    }
    return slot->screen_dib != NULL;
}

/* A deferred desktop owns the duplication until its last GPU copy. Never
 * sample the live screen again after showing the capture windows. */
static void release_frame(IDXGIOutputDuplication *dup, ID3D11Texture2D *texture) {
    ID3D11Texture2D_Release(texture);
    IDXGIOutputDuplication_ReleaseFrame(dup);
    IDXGIOutputDuplication_Release(dup);
}

void win_queue_pixels(win_display_slot_t *slot) {
    if (!slot->desktop) return;
    ID3D11DeviceContext_CopyResource(slot->reader, (ID3D11Resource *)slot->staging,
                                     (ID3D11Resource *)slot->desktop);
    ID3D11DeviceContext_Flush(slot->reader);
    release_frame(slot->held, slot->desktop);
    slot->held = NULL;
    slot->desktop = NULL;
}

static bool map_pixels(win_display_slot_t *slot) {
    if (slot->read_failed) return false;
    if (slot->screen_pixels) return true;
    if (!slot->staging) return false;
    win_queue_pixels(slot);
    D3D11_MAPPED_SUBRESOURCE map;
    HRESULT hr =
        ID3D11DeviceContext_Map(slot->reader, (ID3D11Resource *)slot->staging, 0, D3D11_MAP_READ_WRITE, 0, &map);
    if (FAILED(hr)) {
        /* A removed device cannot service a later mouse move. Rebuild once. */
        if (slot->scene && (hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET)) {
            slot->read_failed = true;
            request_gpu(true);
        }
        return false;
    }
    if (map.RowPitch % 4 || map.RowPitch / 4 < (UINT)slot->pixel_width) {
        ID3D11DeviceContext_Unmap(slot->reader, (ID3D11Resource *)slot->staging, 0);
        return false;
    }
    slot->screen_stride = map.RowPitch / 4;
    slot->screen_pixels = map.pData;
    return true;
}

bool win_read_pixels(win_display_slot_t *slot) {
    return (!slot->probe || win_finish_probe(slot)) && map_pixels(slot);
}

static void release_staging(win_display_slot_t *slot) {
    if (slot->probe) ID3D11Texture2D_Release(slot->probe);
    slot->probe = NULL;
    if (!slot->staging) return;
    if (slot->desktop) release_frame(slot->held, slot->desktop);
    slot->desktop = NULL;
    slot->held = NULL;
    if (slot->screen_pixels) ID3D11DeviceContext_Unmap(slot->reader, (ID3D11Resource *)slot->staging, 0);
    ID3D11Texture2D_Release(slot->staging);
    ID3D11DeviceContext_Release(slot->reader);
    FreeLibrary(slot->d3d);
    slot->staging = NULL;
    slot->reader = NULL;
    slot->d3d = NULL;
    slot->screen_pixels = NULL;
}

#define BLANK_DESKTOP MAKE_HRESULT(SEVERITY_SUCCESS, FACILITY_ITF, 0x201)

typedef struct {
    IDXGIOutputDuplication *dup;
    RECT bounds;
    HRESULT status;
    UINT white;
    bool hdr, masked, compose, preview, affinity;
    ID3D11Texture2D *probe, *desktop;
    RECT sample;
    struct win_scene *scene;
    ID3D11DeviceContext *ctx;
    ID3D11Texture2D *stage;
} desktop_frame_t;

typedef struct {
    HMONITOR monitor;
    RECT bounds;
    PTP_WORK work;
    HBITMAP bitmap;
    uint32_t *pixels;
    bool started, ok;
} gdi_grab_t;

typedef struct {
    win_context_t *win;
    snip_display_list_t *out_list;
    int count;
    bool stale;
    double deadline;
    desktop_frame_t frames[SNIP_MAX_DISPLAYS];
    HWND windows[SNIP_MAX_DISPLAYS];
    gdi_grab_t reads[SNIP_MAX_DISPLAYS];
    int read_count;
} enum_monitor_ctx_t;

/* Queue all outputs before waiting on any of them. Software and HDR paths
 * need the complete frame. The compositor only needs a small initial tile. */
static bool stage_texture(gpu_output_t *item, ID3D11Texture2D *texture, desktop_frame_t *frame) {
    ID3D11Device *device = item->device;
    int w = frame->bounds.right - frame->bounds.left, h = frame->bounds.bottom - frame->bounds.top;
    UINT white = frame->white;
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(texture, &desc);
    DXGI_FORMAT format = white ? DXGI_FORMAT_R16G16B16A16_FLOAT : DXGI_FORMAT_B8G8R8A8_UNORM;
    if (desc.Format != format || desc.Width != (UINT)w || desc.Height != (UINT)h) return false;
    desc.BindFlags = desc.MiscFlags = 0;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ | (white ? 0 : D3D11_CPU_ACCESS_WRITE);
    ID3D11Texture2D *stage = NULL;

    ID3D11DeviceContext *ctx = NULL;
    ID3D11Device_GetImmediateContext(device, &ctx);
    bool compose = frame->compose && item->present && !white;
    /* The last row holds four RGB probes outside the magnifier tile. */
    if (compose && w >= 25 && h >= 19) {
        D3D11_TEXTURE2D_DESC tile = desc;
        tile.Width = 25;
        tile.Height = 20;
        tile.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        if (SUCCEEDED(ID3D11Device_CreateTexture2D(device, &tile, NULL, &frame->probe))) {
            POINT pt;
            if (GetCursorPos(&pt) && PtInRect(&frame->bounds, pt)) {
                int x = pt.x - frame->bounds.left, y = pt.y - frame->bounds.top;
                frame->sample = (RECT){ max(x - 12, 0), max(y - 9, 0), min(x + 13, w), min(y + 10, h) };
            } else
                frame->sample = (RECT){ 0, h - 19, 25, h };
            RECT r = frame->sample;
            D3D11_BOX box = { r.left, r.top, 0, r.right, r.bottom, 1 };
            ID3D11DeviceContext_CopySubresourceRegion(ctx, (ID3D11Resource *)frame->probe, 0, 0, 0, 0,
                                                      (ID3D11Resource *)texture, 0, &box);
            for (int i = 0; i < 4; ++i) {
                int x = i == 2 ? w / 2 : 0, y = i == 0 ? 0 : i == 1 ? h - 1 : i == 2 ? h / 2 : max(0, h - 23);
                box = (D3D11_BOX){ x, y, 0, x + 1, y + 1, 1 };
                ID3D11DeviceContext_CopySubresourceRegion(ctx, (ID3D11Resource *)frame->probe, 0, i, 19, 0,
                                                          (ID3D11Resource *)texture, 0, &box);
            }
            /* The tile can finish while the desktop and selection are composed. */
            ID3D11DeviceContext_Flush(ctx);
        }
    }
    if (compose) {
        if (!frame->scene) frame->scene = win_scene_prepare(item->present, NULL, w, h);
        if (frame->scene && !win_scene_freeze(frame->scene, ctx, texture, w, h))
            win_scene_close(&frame->scene, false);
    }
    if (FAILED(ID3D11Device_CreateTexture2D(device, &desc, NULL, &stage))) {
        ID3D11DeviceContext_Release(ctx);
        return false;
    }
    if (frame->scene && frame->probe) {
        ID3D11Texture2D_AddRef(texture);
        frame->desktop = texture;
    }
    if (!frame->desktop)
        ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)stage, (ID3D11Resource *)texture);
    frame->stage = stage;
    frame->ctx = ctx;
    return true;
}

static void drop_frame(desktop_frame_t *frame) {
    win_scene_close(&frame->scene, false);
    if (frame->stage) {
        ID3D11Texture2D_Release(frame->stage);
        ID3D11DeviceContext_Release(frame->ctx);
    }
    if (frame->probe) ID3D11Texture2D_Release(frame->probe);
    if (frame->desktop)
        release_frame(frame->dup, frame->desktop);
    else if (frame->dup)
        IDXGIOutputDuplication_Release(frame->dup);
}

/* A non-black sample proves this is not a blank virtual output. All dark
 * probes still require the full image before we decide to fall back to GDI.
 * The initial magnifier reads its pixels from this same immutable frame. */
static bool sample_tile(win_display_slot_t *slot, ID3D11Texture2D *probe, RECT r, bool masked) {
    D3D11_MAPPED_SUBRESOURCE map;
    if (FAILED(ID3D11DeviceContext_Map(slot->reader, (ID3D11Resource *)probe, 0, D3D11_MAP_READ, 0, &map)))
        return false;
    /* The software scratch is idle until the desktop has been mapped. */
    int w = r.right - r.left, h = r.bottom - r.top;
    uint32_t bits = 0;
    for (int y = 0; y < h; y++) {
        const uint32_t *p = (uint32_t *)((uint8_t *)map.pData + y * map.RowPitch);
        for (int x = 0; x < w; x++) {
            bits |= p[x];
            slot->back_pixels[y * w + x] = p[x] | 0xff000000u;
        }
    }
    const uint32_t *p = (uint32_t *)((uint8_t *)map.pData + 19 * map.RowPitch);
    bits |= p[0] | p[1] | p[2] | p[3];
    ID3D11DeviceContext_Unmap(slot->reader, (ID3D11Resource *)probe, 0);
    return masked || (bits & 0xffffff) != 0;
}

static bool read_texture(desktop_frame_t *frame, win_display_slot_t *slot, bool preserve, bool defer_probe) {
    ID3D11DeviceContext *ctx = frame->ctx;
    ID3D11Texture2D *stage = frame->stage;
    UINT white = frame->white;
    int w = slot->pixel_width, h = slot->pixel_height;
    if (!white) {
        /* The display worker may release the adapter while this slot is live. */
        if (!GetModuleHandleExW(0, L"d3d11.dll", &slot->d3d)) return false;
        slot->reader = ctx;
        slot->staging = stage;
        frame->stage = NULL;
        if (frame->desktop) {
            slot->desktop = frame->desktop;
            slot->held = frame->dup;
            frame->desktop = NULL;
            frame->dup = NULL;
            if (defer_probe) {
                slot->sample = frame->sample;
                slot->probe = frame->probe;
                slot->masked_probe = frame->masked;
                frame->probe = NULL;
                return true;
            }
            if (sample_tile(slot, frame->probe, frame->sample, frame->masked)) {
                slot->sample = frame->sample;
                return true;
            }
        }
        if (win_read_pixels(slot)) return true;
        release_staging(slot);
        return false;
    }
    D3D11_MAPPED_SUBRESOURCE map;
    bool ok = false;
    if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)stage, 0, D3D11_MAP_READ, 0, &map))) {
        if (map.RowPitch / 8 >= (UINT)w && !shot_hdr_blank(map.pData, map.RowPitch, w, h) &&
            ensure_bitmap(slot)) {
            HdrTransfer *table = NULL;
            ok = shot_scrgb_to_bgra(&table, slot->screen_pixels, w, map.pData, map.RowPitch, w, h, white);
            if (ok && preserve) slot->hdr_pixels = shot_copy_hdr(map.pData, map.RowPitch, w, h);
            free(table);
        }
        ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)stage, 0);
    }
    return ok;
}

/* Some virtual adapters report a successful readback but return opaque black.
 * Probe common non-black areas before checking the entire frame. */
static bool has_color(const win_display_slot_t *slot) {
    const int w = slot->pixel_width, h = slot->pixel_height;
    if (w <= 0 || h <= 0) return false;
    const uint32_t *src = slot->screen_pixels;
    const size_t stride = slot->screen_stride;
    if (src[0] & 0xffffff) return true;
    if ((src[(h - 1) * stride] | src[(h / 2) * stride + w / 2]) & 0xffffff) return true;
    /* Check both edges first. Padding and alpha are not image content. */
    for (int y = 0; y < h; y++) {
        int row = y & 1 ? h - 1 - y / 2 : y / 2;
        const uint32_t *p = src + (size_t)row * stride;
        int x = 0;
        typedef uint32_t rgb4 __attribute__((vector_size(16)));
        rgb4 bits = {0}, block;
        for (; x <= w - 4; x += 4) {
            memcpy(&block, p + x, sizeof block);
            bits |= block;
        }
        if (__builtin_reduce_or(bits) & 0xffffff) return true;
        for (; x < w; x++)
            if (p[x] & 0xffffff) return true;
    }
    return false;
}

/* Start all duplications before waiting for the first refresh. */
static HRESULT duplicate_output(gpu_output_t *item, desktop_frame_t *frame, bool changed) {
    DXGI_OUTPUT_DESC desc;
    if (FAILED(IDXGIOutput1_GetDesc(item->output, &desc)) || !desc.AttachedToDesktop ||
        desc.Monitor != item->monitor)
        return DXGI_ERROR_ACCESS_LOST;
    if (changed) {
        MONITORINFOEXW mi = { .cbSize = sizeof(mi) };
        if (!GetMonitorInfoW(desc.Monitor, (MONITORINFO *)&mi) || lstrcmpiW(mi.szDevice, desc.DeviceName) ||
            !EqualRect(&mi.rcMonitor, &desc.DesktopCoordinates)) return DXGI_ERROR_ACCESS_LOST;
    }
    frame->bounds = desc.DesktopCoordinates;
    int mode = shot_output_mode((IDXGIOutput *)item->output, desc.DeviceName);
    frame->hdr = mode == SHOT_COLOR_HDR;
    if (desc.Rotation != DXGI_MODE_ROTATION_IDENTITY || mode == SHOT_COLOR_GDI ||
        (!frame->hdr && item->use_gdi)) return S_FALSE;
    if (!frame->hdr)
        return IDXGIOutput1_DuplicateOutput(item->output, (IUnknown *)item->device, &frame->dup);
    frame->white = shot_hdr_duplicate(item->output, item->device, desc.DeviceName, &frame->dup);
    return frame->white ? S_OK : S_FALSE;
}

static UINT frame_wait(win_context_t *win, double deadline) {
    double remaining = deadline - win_now_ms(win);
    return remaining > 0 ? (UINT)(remaining + 0.999) : 0;
}

static HRESULT queue_output(win_context_t *win, gpu_output_t *item, desktop_frame_t *source, double deadline) {
    IDXGIOutputDuplication *dup = source->dup;
    DXGI_OUTDUPL_FRAME_INFO frame;
    IDXGIResource *resource;
    HRESULT hr = win_first_frame(dup, frame_wait(win, deadline), &frame, &resource);
    /* Retry a lost duplication once within the same multi-display deadline. */
    if (hr == DXGI_ERROR_ACCESS_LOST && !source->hdr && frame_wait(win, deadline)) {
        IDXGIOutputDuplication_Release(dup);
        source->dup = NULL;
        hr = duplicate_output(item, source, true);
        if (hr != S_OK || !source->dup) return hr;
        dup = source->dup;
        hr = win_first_frame(dup, frame_wait(win, deadline), &frame, &resource);
    }
    if (SUCCEEDED(hr)) {
        ID3D11Texture2D *texture = NULL;
        bool ok = resource && SUCCEEDED(IDXGIResource_QueryInterface(resource, &kTexture2D, (void **)&texture)) &&
                  stage_texture(item, texture, source);
        if (texture) ID3D11Texture2D_Release(texture);
        if (resource) IDXGIResource_Release(resource);
        if (!source->desktop) IDXGIOutputDuplication_ReleaseFrame(dup);
        source->masked = frame.ProtectedContentMaskedOut != FALSE;
        hr = ok ? S_OK : source->masked ? E_ABORT : S_FALSE;
    }
    return hr;
}

/* Resolve the initial opening once in desktop coordinates. An empty
 * opening dims an inactive screen. A full-screen hit needs no mask. */
typedef struct {
    win_context_t *win;
    POINT cursor;
    snip_rect_t region;
    bool fixed;
} selection_plan_t;

static bool preview_box(const selection_plan_t *plan, RECT m, snip_rect_t *box) {
    *box = (snip_rect_t){0};
    if (plan->fixed) {
        snip_rect_t r = plan->region;
        if (r.right <= m.left || r.bottom <= m.top || r.left >= m.right || r.top >= m.bottom) return true;
        if (r.left < m.left || r.top < m.top || r.right > m.right || r.bottom > m.bottom) return false;
        *box = (snip_rect_t){r.left - m.left, r.top - m.top, r.right - m.left, r.bottom - m.top};
    } else {
        if (!PtInRect(&m, plan->cursor)) return true;
        *box = first_snap(plan->win, m, plan->cursor);
        if (box->right <= box->left) return false;
    }
    return box->left || box->top || box->right != m.right - m.left || box->bottom != m.bottom - m.top;
}

static void CALLBACK grab_desktop(PTP_CALLBACK_INSTANCE instance, void *arg, PTP_WORK work);

/* Only prefetch known software outputs. A failed or protected duplication
 * must reach the normal fallback checks before any desktop read. */
static BOOL CALLBACK queue_software(HMONITOR monitor, HDC dc, LPRECT m, LPARAM arg) {
    (void)dc;
    enum_monitor_ctx_t *batch = (enum_monitor_ctx_t *)arg;
    if (batch->read_count >= SNIP_MAX_DISPLAYS) return FALSE;
    gdi_grab_t *job = &batch->reads[batch->read_count++];
    job->monitor = monitor;
    job->bounds = *m;
    job->work = CreateThreadpoolWork(grab_desktop, job, NULL);
    if (job->work) SubmitThreadpoolWork(job->work);
    return TRUE;
}

/* One selection plan for every interactive entry point. The mask uses
 * desktop coordinates even when the source needs rotation or tone mapping. */
static void prime_desktop(enum_monitor_ctx_t *batch, PTP_WORK collect) {
    int monitors = GetSystemMetrics(SM_CMONITORS);
    if (!batch->count) {
        if (monitors > 1 && !snip_core_settings().hdr_output)
            EnumDisplayMonitors(NULL, NULL, queue_software, (LPARAM)batch);
        return;
    }
    if (batch->count != monitors) return;
    RECT bounds[SNIP_MAX_DISPLAYS];
    HWND targets[SNIP_MAX_DISPLAYS] = {0};
    int index[SNIP_MAX_DISPLAYS], n = 0;
    bool remote = GetSystemMetrics(SM_REMOTESESSION) != 0;
    for (int i = 0; i < batch->count; ++i) {
        desktop_frame_t *f = &batch->frames[i];
        if (monitors > 1 && f->status == S_FALSE && !f->hdr)
            queue_software(gpu.outputs[i].monitor, NULL, &f->bounds, (LPARAM)batch);
        if (FAILED(f->status) || !gpu.outputs[i].present || (remote && (f->hdr || !f->dup))) continue;
        index[n] = i;
        bounds[n++] = f->bounds;
    }
    if (!n) return;
    win_overlay_prime(bounds, n, targets);
    for (int j = 0; j < n; ++j) batch->windows[index[j]] = targets[j];
    if (remote) return;
    win_context_t *win = batch->win;
    selection_plan_t plan = {.win = win};
    plan.fixed = snip_core_requested_selection(&plan.region);
    if (!plan.fixed) {
        if (!collect) return;
        WaitForThreadpoolWorkCallbacks(collect, FALSE);
        if (!GetCursorPos(&plan.cursor)) return;
    }
    for (int j = 0; j < n; ++j) {
        int i = index[j];
        desktop_frame_t *f = &batch->frames[i];
        HWND hwnd = targets[j];
        RECT r = bounds[j], current;
        snip_rect_t box;
        if (!hwnd || !preview_box(&plan, r, &box) ||
            !GetWindowRect(hwnd, &current) || !EqualRect(&current, &r)) continue;
        f->affinity = true;
        if (!win_exclude_from_capture(hwnd)) continue;
        f->scene = win_scene_preview(gpu.outputs[i].present, r.right - r.left, r.bottom - r.top, hwnd, box);
        f->preview = win_scene_previewing(f->scene);
    }
    /* One commit per adapter. Keep temporary roots excluded until the
     * software window covers them, including during HDR fallback reads. */
    for (int i = 0; i < batch->count; ++i) {
        desktop_frame_t *f = &batch->frames[i];
        if (f->preview && !win_scene_commit(f->scene)) win_scene_close(&f->scene, false);
        if (f->hdr || !f->dup) {
            if (f->scene) {
                int k = win->shade_count++;
                win->shades[k].hwnd = batch->windows[i];
                win->shades[k].scene = f->scene;
                batch->windows[i] = NULL;
                f->scene = NULL;
            }
            f->affinity = f->preview = false;
        }
    }
}

static void acquire_frames(enum_monitor_ctx_t *batch) {
    for (int i = 0; i < batch->count; ++i) {
        desktop_frame_t *f = &batch->frames[i];
        if (f->status != S_OK || !f->dup) continue;
        gpu_output_t *item = &gpu.outputs[i];
        if (f->compose && !f->hdr && item->present) {
            RECT r = f->bounds;
            f->scene = win_scene_prepare(item->present, f->scene, r.right - r.left, r.bottom - r.top);
        }
        f->status = queue_output(batch->win, item, f, batch->deadline);
        if (f->status != S_OK) win_scene_close(&f->scene, false);
    }
    /* Do not re-include any preview until all outputs have finished reading.
     * Retire a lost target before falling back to a software read. */
    for (int i = 0; i < batch->count; ++i) {
        desktop_frame_t *f = &batch->frames[i];
        if (!f->affinity) continue;
        HWND hwnd = batch->windows[i];
        RECT r;
        if (SetWindowDisplayAffinity(hwnd, WDA_NONE) &&
            (!f->preview || (f->scene && GetWindowRect(hwnd, &r) && EqualRect(&r, &f->bounds)))) continue;
        ShowWindow(hwnd, SW_HIDE);
        win_scene_close(&f->scene, false);
        DestroyWindow(hwnd);
        batch->windows[i] = NULL;
        if (f->status == S_OK) f->status = f->masked ? E_ABORT : S_FALSE;
        if (f->preview && FAILED(DwmFlush())) f->status = E_ABORT;
        f->preview = false;
    }
}

/* GDI remains available if the device is cold, rotated, or temporarily unavailable. */
static HRESULT capture_fast(enum_monitor_ctx_t *batch, win_display_slot_t *slot, bool *hdr) {
    bool preserve = snip_core_settings().hdr_output && !snip_core_picker_mode();
    HRESULT hr = S_FALSE;
    bool known = false;
    for (int i = 0; i < batch->count; ++i) {
        gpu_output_t *item = &gpu.outputs[i];
        if (item->monitor != slot->monitor) continue;
        desktop_frame_t *source = &batch->frames[i];
        hr = source->status;
        if (!EqualRect(&slot->monitor_rect, &source->bounds)) {
            batch->stale = true;
            if (source->masked || hr == E_ABORT) return E_ABORT;
            hr = DXGI_ERROR_ACCESS_LOST;
        }
        if (hr != DXGI_ERROR_ACCESS_LOST) *hdr = source->hdr;
        if (hr == S_OK) {
            /* A masked output never falls back to GDI. Keep multiple
             * displays in the same commit even when one is ready first. */
            RECT bounds;
            HWND target = batch->windows[i];
            bool primed = source->scene && target && GetWindowRect(target, &bounds) &&
                          EqualRect(&bounds, &slot->monitor_rect);
            bool defer_probe = primed && batch->count == 1 && (!source->masked || source->preview);
            if (source->preview && !primed) {
                hr = source->masked ? E_ABORT : S_FALSE;
            } else if (!source->stage || !read_texture(source, slot, preserve, defer_probe)) {
                if (FAILED(ID3D11Device_GetDeviceRemovedReason(item->device))) batch->stale = true;
                hr = source->masked ? E_ABORT : S_FALSE;
            } else if (!source->white && !source->masked && !slot->desktop && !has_color(slot)) {
                release_staging(slot);
                hr = BLANK_DESKTOP;
            } else {
                slot->scene = source->scene;
                source->scene = NULL;
                /* Output order can differ from EnumDisplayMonitors. A reconnect
                 * during acquisition can also move an otherwise valid output. */
                RECT bounds;
                if (slot->scene && batch->windows[i] && GetWindowRect(batch->windows[i], &bounds) &&
                    EqualRect(&bounds, &slot->monitor_rect)) {
                    slot->primed = true;
                    slot->overlay_hwnd = batch->windows[i];
                    batch->windows[i] = NULL;
                }
            }
        }
        if (source->preview && batch->windows[i]) {
            ShowWindow(batch->windows[i], SW_HIDE);
            if (FAILED(DwmFlush())) return E_ABORT;
        }
        known = hr != DXGI_ERROR_ACCESS_LOST;
        if (!known || hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET)
            batch->stale = true;
        break;
    }
    /* A cold device or explicit GDI mode must never be labeled as an FP16 source.
     * WGC verifies that this monitor is HDR before opening a capture session. */
    if (hr != S_OK && hr != E_ABORT && (*hdr || (preserve && !known))) {
        HdrWgc *wgc = shot_wgc_open(slot->monitor, *hdr);
        if (wgc) {
            Img img = { .w = slot->pixel_width, .h = slot->pixel_height,
                        .hdr_out = preserve ? &slot->hdr_pixels : NULL };
            if (ensure_bitmap(slot)) img.px = slot->screen_pixels;
            if (img.px && shot_wgc_read(wgc, &img, &slot->monitor_rect, 100, false)) {
                *hdr = true;
                hr = S_OK;
            }
            shot_wgc_close(wgc);
        }
    }
    return hr;
}

/* Flush the driver's deferred staging allocations after a capture, off the drag path. */
static void trim_gpu(void) {
    if (!TryAcquireSRWLockExclusive(&gpu.lock)) return;
    for (int32_t i = 0; i < gpu.count; i++) {
        ID3D11Device *device = gpu.outputs[i].device;
        if (i && device == gpu.outputs[i - 1].device) continue;
        ID3D11DeviceContext *ctx = NULL;
        ID3D11Device_GetImmediateContext(device, &ctx);
        ID3D11DeviceContext_Flush(ctx);
        ID3D11DeviceContext_Release(ctx);
        IDXGIDevice3 *dx = NULL;
        if (SUCCEEDED(ID3D11Device_QueryInterface(device, &kDevice3, (void **)&dx))) {
            IDXGIDevice3_Trim(dx);
            IDXGIDevice3_Release(dx);
        }
    }
    ReleaseSRWLockExclusive(&gpu.lock);
}

typedef HRESULT(WINAPI *pfn_get_dpi_for_monitor_t)(HMONITOR, int, UINT *, UINT *);

/* Query per-monitor DPI scale factor via dynamically loaded shcore.dll. */
float win_monitor_scale(HMONITOR monitor) {
    static pfn_get_dpi_for_monitor_t get_dpi = NULL;
    static bool probed = false;
    if (!probed) {
        probed = true;
        HMODULE shcore = LoadLibraryExW(L"shcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (shcore != NULL) {
            get_dpi = (pfn_get_dpi_for_monitor_t)(void *)GetProcAddress(shcore, "GetDpiForMonitor");
        }
    }
    if (get_dpi != NULL) {
        UINT dpi_x = 96;
        UINT dpi_y = 96;
        if (SUCCEEDED(get_dpi(monitor, 0, &dpi_x, &dpi_y)) && dpi_x >= 96) {
            return (float)dpi_x / 96.0f;
        }
    }
    return 1.0f;
}

/* Keep the small capture scratch until the user starts editing. On a
 * large drag all changed strips must reach the window in a single blit. */
bool win_prepare_backbuffer(win_display_slot_t *slot) {
    uint32_t *pixels = NULL;
    HDC dc = CreateCompatibleDC(NULL);
    if (!dc) return false;
    HBITMAP dib = win_bitmap(slot->pixel_width, slot->pixel_height, &pixels);
    if (!dib || !SelectObject(dc, dib)) {
        if (dib) DeleteObject(dib);
        DeleteDC(dc);
        return false;
    }
    VirtualFree(slot->back_pixels, 0, MEM_RELEASE);
    slot->back_dc = dc;
    slot->back_dib = dib;
    slot->back_pixels = pixels;
    return true;
}

/* The live picker has a single small surface, shared across monitors. Keep a
 * separate HDR session only for the monitor currently under the pointer. */
static struct {
    HDC dc;
    HBITMAP dib;
    uint32_t *pixels;
    HMONITOR monitor;
    HdrWgc *hdr;
} picker;

static void close_picker(void) {
    shot_wgc_close(picker.hdr);
    if (picker.dc) DeleteDC(picker.dc);
    if (picker.dib) DeleteObject(picker.dib);
    memset(&picker, 0, sizeof(picker));
}

static bool open_picker(void) {
    picker.dc = CreateCompatibleDC(NULL);
    picker.dib = win_bitmap(25, 19, &picker.pixels);
    if (picker.dc && picker.dib && SelectObject(picker.dc, picker.dib)) return true;
    close_picker();
    return false;
}

/* The desktop alpha byte is undefined. Merge the alpha fill with the
 * region copy so a small export never writes to the whole staging surface. */
bool win_capture_read(void *ctx, int32_t display, snip_rect_t rect, uint32_t *pixels) {
    win_context_t *win = ctx;
    if (picker.dc || !pixels || display < 0 || display >= win->display_count) return false;
    win_display_slot_t *slot = &win->slots[display];
    if (rect.left < 0 || rect.top < 0 || rect.right <= rect.left || rect.bottom <= rect.top ||
        rect.right > slot->pixel_width || rect.bottom > slot->pixel_height) return false;
    int w = rect.right - rect.left, h = rect.bottom - rect.top;
    if (slot->probe && !win_finish_probe(slot)) return false;
    if (!slot->screen_pixels && slot->scene && rect.left == slot->sample.left &&
        rect.top == slot->sample.top && rect.right == slot->sample.right && rect.bottom == slot->sample.bottom) {
        memcpy(pixels, slot->back_pixels, (size_t)w * h * 4);
        return true;
    }
    if (!win_read_pixels(slot)) return false;
    for (int i = 0; i < h; ++i) {
        const uint32_t *src = slot->screen_pixels + (size_t)(rect.top + i) * slot->screen_stride + rect.left;
        win_copy_opaque(pixels, src, (size_t)w);
        pixels += w;
    }
    return true;
}

bool win_picker_sample(void *ctx, int32_t display, snip_rect_t rect, uint32_t *pixels) {
    win_context_t *win = ctx;
    if (!pixels || display < 0 || display >= win->display_count) return false;
    win_display_slot_t *slot = &win->slots[display];
    int w = rect.right - rect.left, h = rect.bottom - rect.top;
    if (w < 1 || h < 1 || w > 25 || h > 19 || rect.left < 0 || rect.top < 0 ||
        rect.right > slot->pixel_width || rect.bottom > slot->pixel_height) return false;
    if (!picker.dc) {
        if (win->first_frame && slot->probe) win_preview_selection(slot);
        return win_capture_read(ctx, display, rect, pixels);
    }
    int x = slot->monitor_rect.left + rect.left, y = slot->monitor_rect.top + rect.top;
    if (picker.monitor != slot->monitor) {
        shot_wgc_close(picker.hdr);
        picker.monitor = slot->monitor;
        picker.hdr = shot_wgc_open(slot->monitor, false);
    }
    if (picker.hdr) {
        RECT area = { x, y, x + w, y + h };
        Img img = {.px = pixels, .w = w, .h = h};
        if (shot_wgc_read(picker.hdr, &img, &area, 16, false)) return true;
    }
    HDC screen = GetDC(NULL);
    if (!screen) return false;
    bool ok = BitBlt(picker.dc, 0, 0, w, h, screen, x, y, SRCCOPY | CAPTUREBLT) != FALSE;
    ReleaseDC(NULL, screen);
    if (!ok || !GdiFlush()) return false;
    for (int row = 0; row < h; row++) {
        memcpy(pixels + row * w, picker.pixels + row * 25, (size_t)w * 4);
    }
    return true;
}

/* Release the captured image and compositor scratch without losing the monitor origin. */
static void release_bitmaps(win_display_slot_t *slot) {
    win_scene_close(&slot->scene, false);
    release_staging(slot);
    if (slot->screen_dib != NULL) DeleteObject(slot->screen_dib);
    if (slot->back_dc) DeleteDC(slot->back_dc);
    if (slot->back_dib) DeleteObject(slot->back_dib);
    else if (slot->editor_dib) DeleteObject(slot->editor_dib);
    else if (slot->back_pixels) VirtualFree(slot->back_pixels, 0, MEM_RELEASE);
    slot->back_dc = NULL;
    slot->back_dib = slot->editor_dib = NULL;
    free(slot->hdr_pixels);
    slot->hdr_pixels = NULL;
    slot->screen_dib = NULL;
    slot->screen_pixels = slot->back_pixels = NULL;
}

/* A failed monitor outside a direct region is harmless. If it intersects
 * the request, stop enumeration before the core can export a partial image. */
static BOOL skip_monitor(const RECT *r) {
    return !snip_core_capture_requires((snip_rect_t){r->left, r->top, r->right, r->bottom});
}

/* The worker owns both DCs. The bitmap is transferred only when the
 * second monitor enumeration still describes exactly the same output. */
static void CALLBACK grab_desktop(PTP_CALLBACK_INSTANCE instance, void *arg, PTP_WORK work) {
    (void)instance;
    (void)work;
    gdi_grab_t *job = arg;
    job->started = true;
    RECT m = job->bounds;
    int w = m.right - m.left, h = m.bottom - m.top;
    if (!job->bitmap) job->bitmap = win_bitmap(w, h, &job->pixels);
    if (!job->bitmap) return;
    HDC screen = GetDC(NULL);
    if (!screen) return;
    HDC dc = CreateCompatibleDC(screen);
    if (dc) {
        job->ok = SelectObject(dc, job->bitmap) &&
                  BitBlt(dc, 0, 0, w, h, screen, m.left, m.top, SRCCOPY | CAPTUREBLT) && GdiFlush();
        DeleteDC(dc);
    }
    ReleaseDC(NULL, screen);
}

static void join_grab(gdi_grab_t *job) {
    if (!job->work) return;
    WaitForThreadpoolWorkCallbacks(job->work, TRUE);
    CloseThreadpoolWork(job->work);
    job->work = NULL;
}

static bool capture_gdi(win_display_slot_t *slot, enum_monitor_ctx_t *batch) {
    gdi_grab_t local = {.bounds = slot->monitor_rect, .bitmap = slot->screen_dib, .pixels = slot->screen_pixels};
    gdi_grab_t *job = &local;
    if (batch) {
        for (int i = 0; !local.bitmap && i < batch->read_count; ++i) {
            gdi_grab_t *read = &batch->reads[i];
            if (read->monitor == slot->monitor && EqualRect(&read->bounds, &local.bounds)) {
                job = read;
                break;
            }
        }
        if (job == &local) {
            job->work = CreateThreadpoolWork(grab_desktop, job, NULL);
            if (job->work) SubmitThreadpoolWork(job->work);
        }
        win_overlay_stage(slot);
    }
    join_grab(job);
    if (!job->started) grab_desktop(NULL, job, NULL);
    slot->screen_dib = job->bitmap;
    slot->screen_pixels = job->pixels;
    slot->screen_stride = slot->pixel_width;
    job->bitmap = NULL;
    return job->ok;
}

/* A virtual output may deliver a valid texture containing only black. */
bool win_finish_probe(win_display_slot_t *slot) {
    ID3D11Texture2D *probe = slot->probe;
    slot->probe = NULL;
    bool valid = sample_tile(slot, probe, slot->sample, slot->masked_probe);
    ID3D11Texture2D_Release(probe);
    if (valid) return true;
    bool mapped = map_pixels(slot);
    if (slot->masked_probe) {
        slot->read_failed = !mapped;
        return mapped;
    }
    if (mapped && has_color(slot)) return true;
    /* Hide the preview before GDI reads the desktop. A device failure
     * should not permanently switch a healthy output to software. */
    ShowWindow(slot->overlay_hwnd, SW_HIDE);
    if (FAILED(DwmFlush())) {
        slot->read_failed = true;
        return false;
    }
    release_staging(slot);
    slot->read_failed = !capture_gdi(slot, NULL);
    if (mapped && !slot->read_failed && has_color(slot) && TryAcquireSRWLockExclusive(&gpu.lock)) {
        for (int i = 0; i < gpu.count; i++)
            if (gpu.outputs[i].monitor == slot->monitor) gpu.outputs[i].use_gdi = true;
        ReleaseSRWLockExclusive(&gpu.lock);
    }
    return !slot->read_failed;
}

/* Capture each active monitor into one top-down BGRA surface. */
static BOOL CALLBACK enum_monitor_proc(HMONITOR monitor, HDC hdc, LPRECT rect, LPARAM lparam) {
    (void)hdc;
    enum_monitor_ctx_t *ectx = (enum_monitor_ctx_t *)lparam;
    win_context_t *win = ectx->win;
    if (win->display_count >= SNIP_MAX_DISPLAYS) return skip_monitor(rect);

    int32_t width = rect->right - rect->left;
    int32_t height = rect->bottom - rect->top;
    if (width <= 0 || height <= 0) {
        return TRUE;
    }

    win_display_slot_t *slot = &win->slots[win->display_count];
    memset(slot, 0, sizeof(*slot));
    slot->monitor = monitor;
    slot->display_index = win->display_count;
    slot->monitor_rect = *rect;
    slot->scale_factor = win_monitor_scale(monitor);
    slot->pixel_width = width;
    slot->pixel_height = height;

    snip_display_t *out = &ectx->out_list->displays[win->display_count];
    bool hdr = false;
    HRESULT hr = S_FALSE;
    if (picker.dc) goto describe;
    bool direct = snip_core_direct_capture();
    if (!direct) {
        /* Do not strand a large heap segment behind the first small UI
         * allocation. Direct reads never present a band. */
        size_t bytes = (size_t)max(width, height) * BAND_HEIGHT * sizeof(uint32_t);
        slot->back_pixels = VirtualAlloc(NULL, bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
        if (!slot->back_pixels) return skip_monitor(rect);
    }
    hr = capture_fast(ectx, slot, &hdr);
    if (hr != S_OK) {
        if (hr == E_ABORT) { release_bitmaps(slot); return skip_monitor(rect); }
        if (!capture_gdi(slot, !direct && !snip_core_picker_mode() ? ectx : NULL)) {
            win_overlay_release(slot);
            release_bitmaps(slot);
            return skip_monitor(rect);
        }
        /* Only bypass this output if GDI disproves the black DXGI frame.
         * Switching engines or reconnecting the display resets this decision. */
        if (hr == BLANK_DESKTOP && has_color(slot)) {
            for (int i = 0; i < ectx->count; ++i)
                if (gpu.outputs[i].monitor == monitor) gpu.outputs[i].use_gdi = true;
        }
    }

describe:
    memset(out, 0, sizeof(*out));
    out->display_id = win->display_count;
    out->bounds.left = rect->left;
    out->bounds.top = rect->top;
    out->bounds.right = rect->right;
    out->bounds.bottom = rect->bottom;
    out->scale_factor = slot->scale_factor;
    out->pixel_width = width;
    out->pixel_height = height;
    out->stride_pixels = slot->screen_stride;
    out->pixels_bgra = hdr && hr == S_OK ? slot->screen_pixels : NULL;
    out->native_texture = slot->screen_pixels ? (void *)slot->screen_pixels : (void *)slot->staging;
    out->is_hdr = hdr && hr == S_OK;
    out->hdr_rgba16f = slot->hdr_pixels;
    out->hdr_stride_pixels = slot->hdr_pixels ? width : 0;

    win->display_count++;
    return TRUE;
}

/* Return monotonic clock timestamp in milliseconds via QueryPerformanceCounter. */
double win_now_ms(void *ctx) {
    win_context_t *win = (win_context_t *)ctx;
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return ((double)now.QuadPart * 1000.0) / (double)win->qpc_freq.QuadPart;
}

/* Capture all monitors and open borderless overlay windows. */
bool win_capture_begin(void *ctx, snip_display_list_t *out_displays) {
    assert(ctx != NULL);
    assert(out_displays != NULL);
    win_context_t *win = (win_context_t *)ctx;
    if (win->display_count != 0) return false;
    win->first.start = win_now_ms(ctx);
    win_notice_clear();
    win->snap_count = 0;
    win->snap_mode = snip_core_settings().detect_mode;
    if (snip_core_picker_mode() == 2 && open_picker()) {
        enum_monitor_ctx_t live = {.win = win, .out_list = out_displays};
        EnumDisplayMonitors(NULL, NULL, enum_monitor_proc, (LPARAM)&live);
        uint32_t probe;
        if (win->display_count && win_overlay_open(win) &&
            win_picker_sample(win, 0, (snip_rect_t){0, 0, 1, 1}, &probe)) {
            out_displays->count = win->display_count;
            win->first.grab = win->first.ready = win_now_ms(ctx);
            return true;
        }
        /* Unsupported display affinity, an unavailable tile, or a remote
         * desktop without composition falls back to the normal frozen image. */
        win_capture_end(win);
    }
    enum_monitor_ctx_t ectx = {.win = win, .out_list = out_displays};
    bool direct = snip_core_direct_capture();
    bool snap = !direct && !snip_core_picker_mode();
    PTP_WORK work = snap ? CreateThreadpoolWork(collect_windows, win, NULL) : NULL;
    if (work) SubmitThreadpoolWork(work);
    bool locked = gpu.enabled && TryAcquireSRWLockExclusive(&gpu.lock);
    if (locked) {
        /* An unrelated display event can expire the factory. Validate the
         * outputs now and refresh the adapter list after the overlay closes. */
        bool changed = gpu.factory && !IDXGIFactory1_IsCurrent(gpu.factory);
        gpu.pending |= changed;
        ectx.count = gpu.count;
        for (int i = 0; i < ectx.count; ++i) {
            desktop_frame_t *f = &ectx.frames[i];
            f->compose = snap;
            f->status = duplicate_output(&gpu.outputs[i], f, changed);
        }
    }
    /* Submit the desktop request before querying the window manager.
     * Enumeration can overlap the wait for the first composition. */
    ectx.deadline = win_now_ms(win) + 36;
    if (snap) prime_desktop(&ectx, work);
    if (ectx.count) acquire_frames(&ectx);
    BOOL complete = EnumDisplayMonitors(NULL, NULL, enum_monitor_proc, (LPARAM)&ectx);
    for (int i = 0; i < ectx.read_count; ++i) {
        join_grab(&ectx.reads[i]);
        if (ectx.reads[i].bitmap) DeleteObject(ectx.reads[i].bitmap);
    }
    if (locked) {
        for (int i = 0; i < ectx.count; ++i) {
            if (ectx.windows[i]) DestroyWindow(ectx.windows[i]);
            drop_frame(&ectx.frames[i]);
        }
        ReleaseSRWLockExclusive(&gpu.lock);
        win->refresh_gpu = ectx.stale;
    }
    win->first.grab = win_now_ms(ctx);
    bool ready = win->display_count > 0 && (direct ? complete : win_overlay_open(win));
    if (work) {
        WaitForThreadpoolWorkCallbacks(work, FALSE);
        CloseThreadpoolWork(work);
    } else if (snap && ready) collect_windows(NULL, win, NULL);
    if (!ready) {
        win_capture_end(win);
        return false;
    }
    POINT cursor;
    if (snap && GetCursorPos(&cursor)) {
        out_displays->cursor = (snip_point_t){cursor.x, cursor.y};
        out_displays->has_cursor = true;
    }
    win->first.ready = direct ? 0 : win_now_ms(ctx);
    win->captured_count = win->display_count;
    out_displays->count = win->display_count;
    return true;
}

/* The compositor uses RGB only. Normalize desktop alpha once, when the core
 * actually needs opaque pixels for annotation or output, never on F1. */
bool win_capture_map_cpu(void *ctx, int32_t display_index, snip_display_t *display) {
    assert(ctx != NULL);
    assert(display != NULL);
    win_context_t *win = (win_context_t *)ctx;
    if (display_index < 0 || display_index >= win->display_count) {
        return false;
    }
    win_display_slot_t *slot = &win->slots[display_index];
    if (!win_read_pixels(slot)) return false;
    for (int y = 0; y < slot->pixel_height; ++y)
        win_opaque(slot->screen_pixels + (size_t)y * slot->screen_stride, slot->pixel_width);
    display->pixels_bgra = slot->screen_pixels;
    display->stride_pixels = slot->screen_stride;
    return true;
}

/* Destroy overlay windows and free captured monitor bitmaps. */
void win_capture_end(void *ctx) {
    assert(ctx != NULL);
    win_context_t *win = (win_context_t *)ctx;
    cancel_snap(win);
    win_overlay_close(win);
    if (picker.dc) close_picker();
    win_text_reset();

    for (int32_t i = 0; i < win->display_count; i++) {
        win_display_slot_t *slot = &win->slots[i];
        release_bitmaps(slot);
        for (int32_t k = 0; k < SNIP_LAYER_COUNT; k++) {
            if (slot->layers[k].pixels != NULL) {
                if (!win_borrowed_layer(win, k)) free(slot->layers[k].pixels);
                slot->layers[k].pixels = NULL;
            }
        }
    }
    win->display_count = 0;
    GdiFlush();
    trim_gpu();
    if (win->refresh_gpu || gpu.pending) {
        if (gpu.enabled) request_gpu(win->refresh_gpu);
        win->refresh_gpu = gpu.pending = false;
    }
}

static bool window_bounds(HWND hwnd, RECT *bounds) {
    return SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, bounds, sizeof(*bounds))) ||
           GetWindowRect(hwnd, bounds);
}

static bool capture_window(HWND hwnd, bool foreground) {
    if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return false;
    WCHAR name[32];
    if (GetClassNameW(hwnd, name, ARRAYSIZE(name)) &&
        (!lstrcmpW(name, OVERLAY_CLASS) || !lstrcmpW(name, L"Progman") || !lstrcmpW(name, L"WorkerW") ||
         (foreground && (!lstrcmpW(name, L"Shell_TrayWnd") || !lstrcmpW(name, L"Shell_SecondaryTrayWnd")))))
        return false;
    DWORD cloaked = 0;
    return FAILED(DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) || !cloaked;
}

/* In 1.x preferences ran in a separate process. Keep it eligible, even
 * though its window now shares the process with the capture controls. */
bool win_foreground_bounds(HWND prefs, RECT *bounds) {
    HWND hwnd = GetForegroundWindow();
    DWORD pid;
    return hwnd && hwnd != GetDesktopWindow() && hwnd != GetShellWindow() &&
           GetWindowThreadProcessId(hwnd, &pid) && (pid != GetCurrentProcessId() || hwnd == prefs) &&
           capture_window(hwnd, true) && window_bounds(hwnd, bounds);
}

/* Take one front-to-back DWM snapshot for the lifetime of the frozen screenshot. */
static BOOL CALLBACK snap_enum_proc(HWND hwnd, LPARAM lparam) {
    win_context_t *win = (win_context_t *)lparam;
    if (win->snap_count >= (int32_t)ARRAYSIZE(win->snap_windows)) {
        return FALSE;
    }
    if (!capture_window(hwnd, false)) return TRUE;

    /* A transparent desktop mask may be first in z-order even though the
     * pointer belongs to the window underneath. Keep translucent windows. */
    LONG ex = GetWindowLongW(hwnd, GWL_EXSTYLE);
    if (ex & WS_EX_TRANSPARENT) return TRUE;
    if (ex & WS_EX_LAYERED) {
        BYTE alpha;
        DWORD flags;
        if (GetLayeredWindowAttributes(hwnd, NULL, &alpha, &flags) &&
            (flags & LWA_ALPHA) && !alpha) return TRUE;
    }

    RECT r;
    if (window_bounds(hwnd, &r) && !IsRectEmpty(&r)) {
        win->snap_handles[win->snap_count] = hwnd;
        win->snap_windows[win->snap_count++] = r;
    }
    return TRUE;
}

static void CALLBACK collect_windows(PTP_CALLBACK_INSTANCE instance, void *ctx, PTP_WORK work) {
    (void)instance;
    (void)work;
    EnumWindows(snap_enum_proc, (LPARAM)ctx);
}

/* The native chain is ready on the first frame. One worker follows the latest
 * point, caching siblings as well as hits while the captured window is frozen. */
#define SNAP_TIMER 0x534e
#define SNAP_NODES 512

typedef struct {
    HWND target;
    DWORD pid;
    RECT bounds;
    POINT point;
    LONG generation;
} snap_request_t;

typedef struct {
    RECT rects[SNAP_NODES];
    int count;
} snap_elements_t;

typedef struct {
    snip_rect_t rects[SNIP_MAX_SNAP_RECTS];
    int count;
} snap_chain_t;

static struct {
    snap_request_t request;
    snap_chain_t native;
    snap_elements_t cached;
    RECT monitor;
    int32_t display;
    snip_snap_callback_t callback;
    void *user;
    bool armed, retried;
} pending;

/* The UI thread owns running except while phase is 1. The worker publishes
 * only screen rectangles. A cancelled capture never leaves a callback on it. */
static struct {
    snap_request_t request;
    snap_elements_t found;
    bool expired;
} running;
static volatile LONG snap_generation, snap_phase;

static void cancel_snap(win_context_t *win) {
    pending.request.generation = InterlockedIncrement(&snap_generation);
    if (pending.armed) KillTimer(win->daemon_hwnd, SNAP_TIMER);
    pending.armed = false;
    pending.request.target = NULL;
    pending.cached.count = 0;
}

static int64_t snap_area(snip_rect_t r) {
    return (int64_t)(r.right - r.left) * (r.bottom - r.top);
}

/* Keep the smallest candidates and reserve the client, window and screen at
 * the end of the chain even when many UI elements share a point. */
static void add_snap(snap_chain_t *chain, RECT r) {
    if (!PtInRect(&r, pending.request.point)) return;
    int x = pending.monitor.left, y = pending.monitor.top;
    snip_rect_t local = {r.left - x, r.top - y, r.right - x, r.bottom - y};
    int64_t area = snap_area(local);
    int i = 0;
    while (i < chain->count) {
        snip_rect_t *p = &chain->rects[i];
        if (!memcmp(p, &local, sizeof(local))) return;
        if (snap_area(*p) > area) break;
        i++;
    }
    int end = chain->count;
    if (end == SNIP_MAX_SNAP_RECTS) {
        end -= 4;
        if (i > end) return;
    } else chain->count++;
    memmove(chain->rects + i + 1, chain->rects + i, (size_t)(end - i) * sizeof(local));
    chain->rects[i] = local;
}

static void show_snap(void) {
    snap_chain_t chain = pending.native;
    for (int i = 0; i < pending.cached.count; ++i) {
        RECT r;
        if (PtInRect(&pending.cached.rects[i], pending.request.point) &&
            IntersectRect(&r, &pending.cached.rects[i], &pending.monitor))
            add_snap(&chain, r);
    }
    pending.callback(pending.display, chain.rects, chain.count, pending.user);
}

typedef struct {
    IUIAutomationCondition *all;
    IUIAutomationCacheRequest *cache;
    IUIAutomationElement *branches[SNAP_NODES];
    ULONGLONG deadline;
    int visited, count;
} snap_search_t;

static bool search_more(const snap_search_t *s) {
    return s->visited < SNAP_NODES && GetTickCount64() < s->deadline &&
           InterlockedCompareExchange(&snap_generation, 0, 0) == running.request.generation;
}

/* UIA has structural nodes with no bounds and multiple overlapping branches.
 * Get each level in one call, then follow every possible branch under the point. */
static void search_children(snap_search_t *s, IUIAutomationElement *parent, int depth) {
    if (depth >= 32 || !search_more(s)) return;
    IUIAutomationElementArray *list = NULL;
    if (FAILED(IUIAutomationElement_FindAllBuildCache(parent, TreeScope_Children, s->all, s->cache, &list)) ||
        !list) return;
    int n = 0;
    IUIAutomationElementArray_get_Length(list, &n);
    int first = s->count;
    for (int i = 0; i < n && search_more(s); ++i) {
        s->visited++;
        IUIAutomationElement *el = NULL;
        if (FAILED(IUIAutomationElementArray_GetElement(list, i, &el)) || !el) continue;
        RECT bounds = {0}, r;
        BOOL off = FALSE, control = FALSE;
        CONTROLTYPEID type = 0;
        IUIAutomationElement_get_CachedIsOffscreen(el, &off);
        IUIAutomationElement_get_CachedBoundingRectangle(el, &bounds);
        if (!off && IntersectRect(&r, &running.request.bounds, &bounds)) {
            if (SUCCEEDED(IUIAutomationElement_get_CachedIsControlElement(el, &control)) && control &&
                SUCCEEDED(IUIAutomationElement_get_CachedControlType(el, &type)) &&
                type != UIA_TextControlTypeId && type != UIA_ToolTipControlTypeId && type != UIA_SeparatorControlTypeId)
                running.found.rects[running.found.count++] = r;
        }
        /* Every branch consumes a visit. Gather siblings before descending
         * so a slow subtree cannot hide the rest of this level. */
        if (!off && (IsRectEmpty(&bounds) || PtInRect(&bounds, running.request.point)))
            s->branches[s->count++] = el;
        else IUIAutomationElement_Release(el);
    }
    IUIAutomationElementArray_Release(list);
    for (int i = first; i < s->count; ++i) {
        search_children(s, s->branches[i], depth + 1);
        IUIAutomationElement_Release(s->branches[i]);
    }
    s->count = first;
}

static bool target_unchanged(const snap_request_t *q) {
    DWORD pid = 0;
    RECT r;
    return GetWindowThreadProcessId(q->target, &pid) && pid == q->pid &&
           window_bounds(q->target, &r) && EqualRect(&r, &q->bounds);
}

/* The overlay wins a desktop hit test. Start at the captured top-level window,
 * including providers which expose controls outside the native child HWND. */
static void snap_elements(void) {
    static const GUID cls = {0xe22ad333, 0xb25f, 0x460c, {0x83,0xd0,0x05,0x81,0x10,0x73,0x95,0xc9}};
    static const GUID iid = {0x34723aff, 0x0c9d, 0x49d0, {0x98,0x96,0x7a,0xb5,0x2d,0xf8,0xcd,0x8a}};
    static const PROPERTYID properties[] = {UIA_BoundingRectanglePropertyId, UIA_IsOffscreenPropertyId,
                                            UIA_IsControlElementPropertyId, UIA_ControlTypePropertyId};
    IUIAutomation2 *uia = NULL;
    IUIAutomationElement *root = NULL;
    snap_search_t s = {0};
    if (!target_unchanged(&running.request) ||
        FAILED(CoCreateInstance(&cls, NULL, CLSCTX_INPROC_SERVER, &iid, (void **)&uia))) return;
    if (FAILED(IUIAutomation2_put_ConnectionTimeout(uia, 200)) ||
        FAILED(IUIAutomation2_put_TransactionTimeout(uia, 200)) ||
        FAILED(IUIAutomation2_CreateTrueCondition(uia, &s.all)) ||
        FAILED(IUIAutomation2_CreateCacheRequest(uia, &s.cache))) goto done;
    for (size_t i = 0; i < ARRAYSIZE(properties); ++i)
        if (FAILED(IUIAutomationCacheRequest_AddProperty(s.cache, properties[i]))) goto done;
    s.deadline = GetTickCount64() + 150;
    if (SUCCEEDED(IUIAutomation2_ElementFromHandle(uia, running.request.target, &root)) && root)
        search_children(&s, root, 0);
    running.expired = GetTickCount64() >= s.deadline;
done:
    if (root) IUIAutomationElement_Release(root);
    if (s.cache) IUIAutomationCacheRequest_Release(s.cache);
    if (s.all) IUIAutomationCondition_Release(s.all);
    IUIAutomation2_Release(uia);
}

static void CALLBACK query_elements(PTP_CALLBACK_INSTANCE instance, void *ctx) {
    (void)instance;
    (void)ctx;
    running.found.count = 0;
    running.expired = false;
    if (SUCCEEDED(CoInitializeEx(NULL, COINIT_MULTITHREADED))) {
        snap_elements();
        CoUninitialize();
    }
    if (!target_unchanged(&running.request)) running.found.count = 0;
    InterlockedExchange(&snap_phase, 2);
}

static void CALLBACK snap_timer(HWND hwnd, UINT msg, UINT_PTR id, DWORD time) {
    (void)msg;
    (void)time;
    if (!pending.armed) return;
    LONG phase = InterlockedCompareExchange(&snap_phase, 0, 2);
    if (phase == 1) return;
    bool changed = false;
    if (phase == 2 && pending.request.generation == running.request.generation) {
        size_t bytes = (size_t)running.found.count * sizeof(RECT);
        if (pending.cached.count != running.found.count || memcmp(pending.cached.rects, running.found.rects, bytes)) {
            pending.cached.count = running.found.count;
            memcpy(pending.cached.rects, running.found.rects, bytes);
            changed = true;
        }
        if (pending.request.point.x == running.request.point.x && pending.request.point.y == running.request.point.y) {
            /* A cold provider can spend its whole budget creating the tree.
             * Retry once at rest, never poll an unresponsive window forever. */
            if (running.expired && !pending.retried) pending.retried = true;
            else {
                KillTimer(hwnd, id);
                pending.armed = false;
            }
        }
    }
    if (pending.armed) {
        running.request = pending.request;
        InterlockedExchange(&snap_phase, 1);
        if (!TrySubmitThreadpoolCallback(query_elements, NULL, NULL)) {
            InterlockedExchange(&snap_phase, 0);
            KillTimer(hwnd, id);
            pending.armed = false;
        }
    }
    if (changed) show_snap();
}

/* Clip each child to its parent's client, including mirrored windows. */
static void native_controls(HWND parent, RECT clip) {
    for (int depth = 0; depth < 16; depth++) {
        RECT client, bounds;
        if (!GetClientRect(parent, &client)) break;
        SetLastError(0);
        if (!MapWindowPoints(parent, NULL, (POINT *)&client, 2) && GetLastError()) break;
        if (!IntersectRect(&clip, &clip, &client) || !PtInRect(&clip, pending.request.point)) break;
        if (!depth) add_snap(&pending.native, clip);
        POINT local = pending.request.point;
        SetLastError(0);
        if (!MapWindowPoints(NULL, parent, &local, 1) && GetLastError()) break;
        HWND child = ChildWindowFromPointEx(parent, local, CWP_SKIPINVISIBLE | CWP_SKIPTRANSPARENT);
        if (!child || child == parent || !GetWindowRect(child, &bounds) ||
            !IntersectRect(&clip, &clip, &bounds) || !PtInRect(&clip, pending.request.point)) break;
        add_snap(&pending.native, clip);
        parent = child;
    }
}

/* Use the same native hit chain before and after freezing the desktop.
 * Only the final query may schedule UI Automation or notify the core. */
static RECT native_target(win_context_t *win, RECT m, POINT pt) {
    pending.monitor = m;
    pending.request.point = pt;
    pending.native.count = 0;
    add_snap(&pending.native, m);
    for (int i = 0; i < win->snap_count; i++) {
        RECT r;
        if (!PtInRect(&win->snap_windows[i], pt) || !IntersectRect(&r, &m, &win->snap_windows[i])) continue;
        add_snap(&pending.native, r);
        if (win->snap_mode != 1) native_controls(win->snap_handles[i], r);
        return r;
    }
    return (RECT){0};
}

/* The window under the cursor opens the interactive selection at its bounds. */
static snip_rect_t first_snap(win_context_t *win, RECT m, POINT pt) {
    RECT r = native_target(win, m, pt);
    if (r.right - r.left < 4 || r.bottom - r.top < 4) return (snip_rect_t){0};
    return (snip_rect_t){r.left, r.top, r.right, r.bottom};
}

void win_snap_query_async(void *ctx,
                          int32_t display_index,
                          snip_point_t point,
                          snip_snap_callback_t callback,
                          void *user_data) {
    win_context_t *win = ctx;
    if (!win || !callback || display_index < 0 || display_index >= win->display_count) return;
    pending.native.count = 0;
    RECT m = win->slots[display_index].monitor_rect;
    POINT pt = {m.left + point.x, m.top + point.y};
    snap_request_t *q = &pending.request;
    bool moved = q->point.x != pt.x || q->point.y != pt.y;
    pending.monitor = m;
    q->point = pt;
    add_snap(&pending.native, m);
    pending.display = display_index;
    pending.callback = callback;
    pending.user = user_data;
    HWND target = NULL;
    for (int i = 0; i < win->snap_count; i++) {
        RECT r;
        if (!PtInRect(&win->snap_windows[i], pt) || !IntersectRect(&r, &m, &win->snap_windows[i])) continue;
        add_snap(&pending.native, r);
        if (win->snap_mode == 1) break;
        HWND hwnd = win->snap_handles[i];
        native_controls(hwnd, r);
        if (win->snap_mode == 2 && win->daemon_hwnd && GetWindowThreadProcessId(hwnd, &q->pid) &&
            q->pid != GetCurrentProcessId()) {
            target = hwnd;
            q->bounds = win->snap_windows[i];
        }
        break;
    }
    /* Invalidate only on a different window. Restarting the timer for every
     * pixel of motion would prevent any result until the mouse stopped. */
    if (q->target != target) {
        cancel_snap(win);
        q->target = target;
        moved = true;
    }
    if (target && moved) {
        pending.retried = false;
        if (!pending.armed) pending.armed = SetTimer(win->daemon_hwnd, SNAP_TIMER, 24, snap_timer) != 0;
    }
    show_snap();
}

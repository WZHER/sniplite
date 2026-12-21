/* Only the OCR worker maps the optional PP-OCRv6 module. The daemon
 * owns clipboard operations, notifications and result windows. */
#include "win_platform.h"
#include "win_labels.h"
#include <stdlib.h>
#include <string.h>

typedef struct win_ocr_job {
    HWND daemon;
    snip_ocr_callback_t callback;
    void *user_data;
    uint32_t *pixels;
    int32_t width, height;
    bool table;
    char *text;
    size_t length;
    LONG done;
    HRESULT status;
    void *view;
} win_ocr_job_t;

static HRESULT format_lines(win_ocr_job_t *job, char **texts, size_t *lens, snip_rect_t *rects,
                            UINT32 count, size_t total, bool table) {
    HRESULT hr = S_OK;
    size_t cap = total + (table ? (size_t)count * 64 : 0);
    job->text = (char *)malloc(cap);
    if (!job->text) hr = E_OUTOFMEMORY;
    else if (table) {
        job->length = snip_core_format_ocr_table(rects, (const char *const *)texts, lens, count, job->text, cap);
    }
    if (job->text && !job->length) {
        for (UINT32 i = 0; i < count; i++) {
            if (!lens[i]) continue;
            if (job->length) {
                job->text[job->length++] = '\r';
                job->text[job->length++] = '\n';
            }
            memcpy(job->text + job->length, texts[i], lens[i]);
            job->length += lens[i];
        }
        job->text[job->length] = 0;
    } else if (job->length) {
        /* The shared formatter emits LF. Win32 multiline edits expect CRLF. */
        size_t end = job->length;
        for (size_t i = 0; i < job->length; i++) end += job->text[i] == '\n';
        size_t i = job->length;
        job->length = end;
        job->text[end] = 0;
        while (i) {
            char c = job->text[--i];
            job->text[--end] = c;
            if (c == '\n') job->text[--end] = '\r';
        }
    }
    return hr;
}

/* The module lends UTF-8 spans for one callback. Its detector caps the
 * number of boxes at 4000. This scratch lives only on the OCR worker. */
typedef struct {
    UINT32 count;
    bool failed;
    size_t total;
    char *texts[4000];
    size_t lens[4000];
    snip_rect_t rects[4000];
} offline_lines_t;

static void __cdecl collect_line(void *ctx, int left, int top, int right, int bottom,
                                 const char *text, int bytes) {
    offline_lines_t *lines = ctx;
    if (lines->failed || bytes <= 0) return;
    UINT32 i = lines->count;
    if (i == ARRAYSIZE(lines->texts) || !(lines->texts[i] = malloc((size_t)bytes))) {
        lines->failed = true;
        return;
    }
    memcpy(lines->texts[i], text, bytes);
    lines->lens[i] = bytes;
    lines->rects[i] = (snip_rect_t){left, top, right, bottom};
    lines->total += (size_t)bytes + 2;
    lines->count++;
}

static HRESULT offline_recognize(win_ocr_job_t *job) {
    offline_lines_t *lines = calloc(1, sizeof(*lines));
    if (!lines) return E_OUTOFMEMORY;
    HRESULT hr = E_FAIL;
    if (win_ocr_offline(job->pixels, job->width, job->height, collect_line, lines) && !lines->failed) {
        bool table = job->table && lines->count > 1 && lines->count <= 1024;
        hr = lines->count ? format_lines(job, lines->texts, lines->lens, lines->rects, lines->count,
                                         lines->total + 1, table) : S_FALSE;
    }
    for (UINT32 i = 0; i < lines->count; ++i) free(lines->texts[i]);
    free(lines);
    return hr;
}

/* The inference runtime retains a large heap after the last session exits.
 * Run it in a short-lived copy of this EXE. One unnamed mapping holds the
 * pixels and, on success, the UTF-8 result. No image is written to disk. */
typedef struct {
    DWORD width, height, table, length;
} exchange_t;

static size_t exchange_size(int width, int height) {
    size_t bytes = (size_t)width * height * 4;
    return max(bytes, 65536) + sizeof(exchange_t);
}

/* Keep the model warm for repeated selections, never on normal startup.
 * The daemon lends exactly one mapping and two auto-reset events. */
enum { OCR_IDLE = 30000, OCR_TIMER = 0x6f01, OCR_HINT = 0x6f02 };
static struct {
    HANDLE map, request, result, process;
    exchange_t *info;
    size_t size;
} worker;

int win_ocr_child(const char *handle) {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    char *end;
    HANDLE map = (HANDLE)(uintptr_t)strtoul(handle, &end, 10);
    HANDLE request = NULL, result = NULL;
    if (*end == ',') {
        request = (HANDLE)(uintptr_t)strtoul(end + 1, &end, 10);
        if (!request || *end != ',') return 1;
        result = (HANDLE)(uintptr_t)strtoul(end + 1, &end, 10);
        if (!result) return 1;
    }
    if (!map || *end) return 1;
    exchange_t *info = MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, 0);
    MEMORY_BASIC_INFORMATION region;
    if (!info || !VirtualQuery(info, &region, sizeof(region)) ||
        region.RegionSize < sizeof(*info) + 65536) return 1;
    /* A shortcut can start the worker while the user is still choosing
     * the region. No desktop pixels leave the host until mouse-up. */
    if (request && !win_ocr_offline(NULL, 0, 0, NULL, NULL)) return 1;
    do {
        if (request && WaitForSingleObject(request, OCR_IDLE + 5000) != WAIT_OBJECT_0) break;
        int w = info->width, h = info->height;
        if (request && !w) break;
        if (w <= 0 || h <= 0 || (int64_t)w * h > (1 << 28) || exchange_size(w, h) > region.RegionSize)
            return 1;
        win_ocr_job_t job = {.pixels = (uint32_t *)(info + 1), .width = w, .height = h, .table = !!info->table};
        if (FAILED(offline_recognize(&job)) || job.length > region.RegionSize - sizeof(*info)) return 1;
        if (job.length) memcpy(info + 1, job.text, job.length);
        info->length = (DWORD)job.length;
        free(job.text);
        if (result && !SetEvent(result)) return 1;
    } while (request);
    return 0;
}

/* The UI owns the mapping. Only process startup runs in parallel with
 * selection, and must finish before the handles can be reused or freed. */
static PTP_WORK warmup;

static void finish_warmup(void) {
    if (!warmup) return;
    WaitForThreadpoolWorkCallbacks(warmup, FALSE);
    CloseThreadpoolWork(warmup);
    warmup = NULL;
}

static void release_worker(bool wait) {
    finish_warmup();
    if (worker.process) {
        worker.info->width = 0;
        SetEvent(worker.request);
        if (wait && WaitForSingleObject(worker.process, 750) == WAIT_TIMEOUT)
            TerminateProcess(worker.process, 1);
        CloseHandle(worker.process);
    }
    if (worker.info) UnmapViewOfFile(worker.info);
    if (worker.map) CloseHandle(worker.map);
    if (worker.request) CloseHandle(worker.request);
    if (worker.result) CloseHandle(worker.result);
    memset(&worker, 0, sizeof(worker));
}

void win_ocr_stop(void) {
    release_worker(true);
}

static HRESULT launch_worker(void) {
    wchar_t app[MAX_PATH], command[MAX_PATH + 64];
    DWORD n = GetModuleFileNameW(NULL, app, MAX_PATH);
    if (!n || n >= MAX_PATH) return E_FAIL;
    HANDLE handles[] = {worker.map, worker.request, worker.result};
    wsprintfW(command, L"\"%s\" --ocr-worker=%lu,%lu,%lu", app, (DWORD)(uintptr_t)worker.map,
              (DWORD)(uintptr_t)worker.request, (DWORD)(uintptr_t)worker.result);
    STARTUPINFOEXW si = {.StartupInfo.cb = sizeof(si)};
    PROCESS_INFORMATION pi;
    SIZE_T bytes = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &bytes);
    si.lpAttributeList = malloc(bytes);
    if (!si.lpAttributeList) return E_OUTOFMEMORY;
    bool started = false;
    if (InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &bytes)) {
        started = UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                     handles, sizeof(handles), NULL, NULL) &&
                  CreateProcessW(app, command, NULL, NULL, TRUE, EXTENDED_STARTUPINFO_PRESENT,
                                 NULL, NULL, &si.StartupInfo, &pi);
        DeleteProcThreadAttributeList(si.lpAttributeList);
    }
    free(si.lpAttributeList);
    if (!started) return E_FAIL;
    CloseHandle(pi.hThread);
    worker.process = pi.hProcess;
    return S_OK;
}

static HRESULT run_offline(win_ocr_job_t *job) {
    if (!worker.process && FAILED(launch_worker())) return E_FAIL;
    HANDLE wait[] = {worker.result, worker.process};
    if (!SetEvent(worker.request)) return E_FAIL;
    DWORD result = WaitForMultipleObjects(ARRAYSIZE(wait), wait, FALSE, 30000);
    if (result != WAIT_OBJECT_0) {
        if (result == WAIT_TIMEOUT) TerminateProcess(worker.process, 1);
        return E_FAIL;
    }
    const exchange_t *info = job->view;
    if (info->length > exchange_size(job->width, job->height) - sizeof(*info)) return E_FAIL;
    if (!info->length) return S_FALSE;
    job->text = malloc((size_t)info->length + 1);
    if (!job->text) return E_OUTOFMEMORY;
    job->length = info->length;
    memcpy(job->text, info + 1, job->length);
    job->text[job->length] = 0;
    return S_OK;
}
static void CALLBACK ocr_worker(PTP_CALLBACK_INSTANCE instance, void *context) {
    (void)instance;
    win_ocr_job_t *job = (win_ocr_job_t *)context;
    HWND daemon = job->daemon;
    job->status = run_offline(job);
    InterlockedExchange(&job->done, 1);
    PostMessageW(daemon, WM_OCR_READY, 0, 0);
}

static bool recognizing;

static void CALLBACK ocr_timer(HWND hwnd, UINT msg, UINT_PTR id, DWORD time) {
    (void)msg; (void)time;
    /* KillTimer cannot retract a callback already queued on the UI thread. */
    if (recognizing != (id == OCR_HINT)) return;
    KillTimer(hwnd, id);
    win_label_t text;
    if (id == OCR_HINT) win_ocr_notice(win_label(text, WL_RECOGNIZING_TEXT), 0);
    else release_worker(false);
}

static bool reserve_worker(size_t size) {
    finish_warmup();


    if (worker.size < size || (worker.process && WaitForSingleObject(worker.process, 0) != WAIT_TIMEOUT))
        release_worker(false);
    if (!worker.info) {
        SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
        worker.size = max(size, 4 * 1024 * 1024);
        worker.map = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, (DWORD)worker.size, NULL);
        worker.request = CreateEventW(&sa, FALSE, FALSE, NULL);
        worker.result = CreateEventW(&sa, FALSE, FALSE, NULL);
        if (worker.map && worker.request && worker.result)
            worker.info = MapViewOfFile(worker.map, FILE_MAP_WRITE, 0, 0, worker.size);
    }
    return worker.info != NULL;
}

static void CALLBACK start_worker(PTP_CALLBACK_INSTANCE instance, void *ctx, PTP_WORK work) {
    (void)instance;
    (void)ctx;
    (void)work;
    launch_worker(); /* A failed warmup is retried by run_offline. */
}

void win_ocr_prepare(win_context_t *win) {
    if (win->ocr_job || warmup || worker.process || !snip_core_is_capturing()) return;
    if (!win_ocr_packed() && !win_ocr_installed()) return;
    if (!reserve_worker(4 * 1024 * 1024) ||
        !SetTimer(win->daemon_hwnd, OCR_TIMER, OCR_IDLE, ocr_timer)) {
        win_ocr_stop();
        return;
    }
    warmup = CreateThreadpoolWork(start_worker, NULL, NULL);
    if (warmup) SubmitThreadpoolWork(warmup);

}

/* Copy before returning: the Zig selection is released immediately after dispatch. */
bool win_ocr_recognize_async(void *ctx,
                             const uint32_t *px,
                             int32_t w,
                             int32_t h,
                             int32_t stride,
                             snip_ocr_callback_t callback,
                             void *user_data) {
    win_context_t *win = (win_context_t *)ctx;
    if (!win || !px || !callback || w <= 0 || h <= 0 || stride < w || win->ocr_job) return false;
    if ((uint32_t)w > UINT32_MAX / 4 / (uint32_t)h) return false;
    win_ocr_job_t *job = (win_ocr_job_t *)calloc(1, sizeof(*job));
    if (!job) return false;
    job->daemon = win->daemon_hwnd;
    job->callback = callback;
    job->user_data = user_data;
    job->table = snip_core_settings().ocr_table;
    job->width = w;
    job->height = h;
    size_t size = exchange_size(w, h);
    if (size > (1u << 30) + sizeof(exchange_t)) { free(job); return false; }
    win_notice_anchor();
    if (!worker.process && !win_ocr_packed() && !win_ocr_installed()) {
        win_label_t text;
        win_ocr_notice(win_label(text, WL_INSTALL_OCR_IN_PREFERENCES_FIRST), 3000);
        free(job);
        return false;
    }
    KillTimer(job->daemon, OCR_TIMER);
    if (reserve_worker(size)) {
        *worker.info = (exchange_t){w, h, job->table, 0};
        job->view = worker.info;
        job->pixels = (uint32_t *)(worker.info + 1);
        for (int32_t y = 0; y < h; y++) {
            memcpy(job->pixels + (size_t)y * w, px + (size_t)y * stride, (size_t)w * 4);
        }
        if (TrySubmitThreadpoolCallback(ocr_worker, job, NULL)) {
            win->ocr_job = job;
            recognizing = true;
            SetTimer(job->daemon, OCR_HINT, 160, ocr_timer);
            return true;
        }
    }
    win_ocr_stop();
    free(job);
    return false;
}

/* Never treat an external window message as a pointer to a recognition result. */
void win_ocr_complete(win_context_t *win) {
    win_ocr_job_t *job = win->ocr_job;
    if (!job || !InterlockedCompareExchange(&job->done, 0, 1)) return;
    win->ocr_job = NULL;
    recognizing = false;
    bool panel = snip_core_ocr_pending();
    bool ok = SUCCEEDED(job->status) && job->length != 0;
    KillTimer(job->daemon, OCR_HINT);
    win_ocr_notice(NULL, 0);
    if (FAILED(job->status)) win_ocr_stop();
    else if (!SetTimer(job->daemon, OCR_TIMER, OCR_IDLE, ocr_timer)) win_ocr_stop();
    win->ocr_delivering = true;
    job->callback(ok ? job->text : "", job->length, ok, job->user_data);
    win->ocr_delivering = false;
    if (!ok && (!panel || FAILED(job->status))) {
        win_label_t text;
        win_ocr_notice(win_label(text, FAILED(job->status) ? WL_OCR_FAILED_CHECK_THE_OCR_FILES :
                                                         WL_NO_TEXT_WAS_RECOGNIZED), 2200);
    }
    free(job->text);
    free(job);
}

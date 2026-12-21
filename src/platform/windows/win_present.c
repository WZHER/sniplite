/* DirectComposition keeps the frozen desktop on the adapter. The SDK only
 * exposes these interfaces in C++. Use the same ABI as the WinRT bridge. */
#include "win_media.h"

typedef struct Surface Surface;
typedef struct Visual Visual;
typedef struct Target Target;
typedef struct Device Device;
struct Surface {
    const struct {
        IUnknownVtbl base;
        HRESULT(WINAPI *begin)(Surface *, const RECT *, REFIID, void **, POINT *);
        HRESULT(WINAPI *end)(Surface *);
    } *vt;
};
struct Visual {
    const struct {
        IUnknownVtbl base;
        void *x_anim, *x, *y_anim, *y, *matrix_anim;
        HRESULT(WINAPI *transform)(Visual *, const float *);
        void *parent, *effect;
        HRESULT(WINAPI *interpolation)(Visual *, int);
        HRESULT(WINAPI *border)(Visual *, int);
        void *clip_object, *clip_rect;
        HRESULT(WINAPI *content)(Visual *, Surface *);
        HRESULT(WINAPI *add)(Visual *, Visual *, BOOL, Visual *);
    } *vt;
};
struct Target {
    const struct {
        IUnknownVtbl base;
        HRESULT(WINAPI *root)(Target *, Visual *);
    } *vt;
};
struct Device {
    const struct {
        IUnknownVtbl base;
        HRESULT(WINAPI *commit)(Device *);
        HRESULT(WINAPI *wait)(Device *);
        void *stats;
        HRESULT(WINAPI *target)(Device *, HWND, BOOL, Target **);
        HRESULT(WINAPI *visual)(Device *, Visual **);
        HRESULT(WINAPI *surface)(Device *, UINT, UINT, DXGI_FORMAT, DXGI_ALPHA_MODE, Surface **);
    } *vt;
};

#define DIM_BGRA 0x70000000u

struct win_present {
    HMODULE lib;
    Device *dev;
    Surface *dim;
    /* The display worker and the UI can release the same adapter independently. */
    LONG refs;
    bool dirty;
};

struct plane {
    Surface *image;
    int width, height;
};

struct win_scene {
    struct plane planes[SNIP_LAYER_COUNT];
    struct win_present *present;
    Target *target;
    Visual *layers[SNIP_LAYER_COUNT];
};

static void scene_release(void *ptr) {
    if (ptr) IUnknown_Release((IUnknown *)ptr);
}

bool win_scene_close(struct win_scene **ptr, bool reuse) {
    struct win_scene *s = *ptr;
    if (!s) return true;
    *ptr = NULL;
    /* An empty target is reused before the next frame is available. Do
     * not expose its old desktop on a quick Esc followed by F1. */
    Device *dev = s->present->dev;
    bool empty = !s->target || (SUCCEEDED(s->target->vt->root(s->target, NULL)) &&
                                SUCCEEDED(dev->vt->commit(dev)) && (!reuse || SUCCEEDED(dev->vt->wait(dev))));
    for (int i = 0; i < SNIP_LAYER_COUNT; i++) {
        scene_release(s->planes[i].image);
        scene_release(s->layers[i]);
    }
    scene_release(s->target);
    win_present_release(s->present);
    free(s);
    return empty;
}

/* DWM may return a tile in the middle of its atlas. BeginDraw's offset is
 * the destination of the first updated pixel, not the origin of the layer. */
static bool upload(struct win_scene *s, ID3D11DeviceContext *dc, int k, int w, int h, const uint32_t *pixels,
                   ID3D11Texture2D *frame, const snip_rect_t *area) {
    static const GUID texture = {
        0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c }
    };
    struct plane *p = &s->planes[k];
    bool fresh = !p->image || p->width != w || p->height != h;
    if (fresh) {
        Device *dev = s->present->dev;
        DXGI_ALPHA_MODE alpha = frame ? DXGI_ALPHA_MODE_IGNORE : DXGI_ALPHA_MODE_PREMULTIPLIED;
        scene_release(p->image);
        p->image = NULL;
        if (FAILED(dev->vt->surface(dev, w, h, DXGI_FORMAT_B8G8R8A8_UNORM, alpha, &p->image))) return false;
        p->width = w;
        p->height = h;
        area = NULL;
    }
    RECT r = { 0, 0, w, h };
    if (area) {
        r = (RECT){ area->left, area->top, area->right, area->bottom };
        if (IsRectEmpty(&r)) return true;
    }
    Surface *image = p->image;
    ID3D11Texture2D *dst;
    POINT offset;
    if (FAILED(image->vt->begin(image, area ? &r : NULL, &texture, (void **)&dst, &offset))) return false;
    D3D11_BOX box = { 0, 0, 0, r.right - r.left, r.bottom - r.top, 1 };
    if (frame) {
        ID3D11DeviceContext_CopySubresourceRegion(dc, (ID3D11Resource *)dst, 0, offset.x, offset.y, 0,
                                                  (ID3D11Resource *)frame, 0, &box);
    } else {
        box.left = offset.x;
        box.top = offset.y;
        box.right += offset.x;
        box.bottom += offset.y;
        ID3D11DeviceContext_UpdateSubresource(dc, (ID3D11Resource *)dst, 0, &box,
                                              pixels + (size_t)r.top * w + r.left, w * 4, 0);
    }
    scene_release(dst);
    if (FAILED(image->vt->end(image))) return false;
    Visual *v = s->layers[k];
    return !v || !fresh || SUCCEEDED(v->vt->content(v, image));
}

struct win_present *win_present_ref(struct win_present *p) {
    if (p) InterlockedIncrement(&p->refs);
    return p;
}

void win_present_release(struct win_present *p) {
    if (p && !InterlockedDecrement(&p->refs)) {
        scene_release(p->dim);
        scene_release(p->dev);
        if (p->lib) FreeLibrary(p->lib);
        free(p);
    }
}

struct win_present *win_present_open(ID3D11Device *device) {
    static const GUID iid_device = {
        0xc37ea93a, 0xe7aa, 0x450d, { 0xb1, 0x6f, 0x97, 0x46, 0xcb, 0x04, 0x07, 0xf3 }
    };
    static const GUID iid_dxgi = {
        0x54ec77fa, 0x1377, 0x44e6, { 0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c }
    };
    struct win_present *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->refs = 1;
    s->lib = LoadLibraryExW(L"dcomp.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    HRESULT(WINAPI * create)(IDXGIDevice *, REFIID, void **) =
        s->lib ? (void *)GetProcAddress(s->lib, "DCompositionCreateDevice") : NULL;
    IDXGIDevice *dxgi;
    if (create && SUCCEEDED(ID3D11Device_QueryInterface(device, &iid_dxgi, (void **)&dxgi))) {
        HRESULT hr = create(dxgi, &iid_device, (void **)&s->dev);
        scene_release(dxgi);
        if (SUCCEEDED(hr)) {
            /* A single immutable texel covers all four sides of the selection.
             * Initialize the upload path before F1 without touching the desktop. */
            struct win_scene prep = { .present = s };
            ID3D11DeviceContext *dc;
            ID3D11Device_GetImmediateContext(device, &dc);
            const uint32_t pixel = DIM_BGRA;
            if (upload(&prep, dc, 0, 1, 1, &pixel, NULL, NULL) && SUCCEEDED(s->dev->vt->commit(s->dev)))
                s->dim = prep.planes[0].image;
            else
                scene_release(prep.planes[0].image);
            scene_release(dc);
            return s;
        }
    }
    win_present_release(s);
    return NULL;
}

struct win_scene *win_scene_freeze(struct win_present *p, ID3D11DeviceContext *dc, ID3D11Texture2D *frame, int w,
                                   int h) {
    if (!p) return NULL;
    struct win_scene *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->present = win_present_ref(p);
    if (SUCCEEDED(p->dev->vt->visual(p->dev, &s->layers[0])) && upload(s, dc, 0, w, h, NULL, frame, NULL))
        return s;
    win_scene_close(&s, false);
    return NULL;
}

bool win_scene_present(win_display_slot_t *slot) {
    struct win_scene *s = slot->scene;
    Device *dev = s->present->dev;
    Visual *root = s->layers[0];
    bool changed = !s->target;
    if (!s->target) {
        if (FAILED(dev->vt->target(dev, slot->overlay_hwnd, TRUE, &s->target)) ||
            FAILED(s->target->vt->root(s->target, root)))
            return false;
    }
    /* Keep hidden visuals in the same z order, but drop their backing store. */
    Visual *prev = NULL;
    for (int k = 1; k < SNIP_LAYER_COUNT; k++) {
        win_layer_t *l = &slot->layers[k];
        Visual *v = s->layers[k];
        if (!l->visible) {
            if (v && l->prev_visible) {
                if (FAILED(v->vt->content(v, NULL))) return false;
                scene_release(s->planes[k].image);
                s->planes[k].image = NULL;
                changed = true;
            }
            if (v) prev = v;
            continue;
        }
        if (l->opacity != 255) return false;
        snip_rect_t r = l->frame;
        if (!l->is_solid && (l->width > r.right - r.left || l->height > r.bottom - r.top)) return false;
        if (!v) {
            if (FAILED(dev->vt->visual(dev, &s->layers[k]))) return false;
            v = s->layers[k];
            /* Insert above the previous layer. With no predecessor, TRUE
             * inserts at the bottom, even if higher layers already exist. */
            if (FAILED(root->vt->add(root, v, TRUE, prev)) || FAILED(v->vt->interpolation(v, 0)) ||
                FAILED(v->vt->border(v, 1)))
                return false;
        }
        prev = v;
        if (!l->prev_visible || l->dirty || l->dirty_rect.right > l->dirty_rect.left) {
            bool solid = l->is_solid;
            if (!solid && !l->pixels) return false;
            if (solid && l->solid_bgra == DIM_BGRA && s->present->dim) {
                if (FAILED(v->vt->content(v, s->present->dim))) return false;
                scene_release(s->planes[k].image);
                s->planes[k].image = NULL;
            } else if (!upload(s, slot->reader, k, solid ? 1 : l->width, solid ? 1 : l->height,
                        solid ? &l->solid_bgra : l->pixels, NULL, NULL))
                return false;
            changed = true;
        } else if (k == SNIP_LAYER_CANVAS && slot->patch_count) {
            for (unsigned i = 0; i < slot->patch_count; ++i) {
                if (!upload(s, slot->reader, k, l->width, l->height, l->pixels, NULL, &slot->patches[i]))
                    return false;
            }
            changed = true;
        }
        if (!l->prev_visible || memcmp(&l->prev_frame, &r, sizeof(r)) || l->dirty) {
            float m[6] = { l->is_solid ? r.right - r.left : 1, 0,      0,
                           l->is_solid ? r.bottom - r.top : 1, r.left, r.top };
            if (FAILED(v->vt->transform(v, m))) return false;
            changed = true;
        }
    }
    s->present->dirty |= changed;
    return true;
}

bool win_scene_commit(struct win_scene *s) {
    if (!s || !s->present->dirty) return true;
    Device *d = s->present->dev;
    if (FAILED(d->vt->commit(d))) return false;
    s->present->dirty = false;
    return true;
}

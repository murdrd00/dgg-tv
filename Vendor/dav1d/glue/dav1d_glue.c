#include "dav1d_glue.h"
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct DGGAV1 {
    Dav1dContext *c;
    Dav1dData data;
    Dav1dPicture pic;
    int hasPic;
    int zeroCopy;
    pthread_mutex_t poolLock;
    CVPixelBufferPoolRef pool;
    int poolW, poolH;
    OSType poolFormat;
};

// What a picture's memory came from: a pixel buffer, or plain memory.
typedef struct {
    CVPixelBufferRef buffer; // NULL for plain memory
    void *memory;
    atomic_int locked;
} Backing;

// The pool behind the zero-copy pictures. dav1d asks for planes 64-byte
// aligned, sized up to a multiple of 128 pixels, with 64 bytes to spare at the
// end; extended pixels give the room, and the picture shows only w x h.
static CVPixelBufferPoolRef poolFor(DGGAV1 *ctx, int w, int h, OSType format) {
    pthread_mutex_lock(&ctx->poolLock);
    if (!ctx->pool || ctx->poolW != w || ctx->poolH != h || ctx->poolFormat != format) {
        if (ctx->pool) CVPixelBufferPoolRelease(ctx->pool);
        ctx->pool = NULL;
        const int aw = (w + 127) & ~127, ah = (h + 127) & ~127;
        CFMutableDictionaryRef a = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                             &kCFTypeDictionaryValueCallBacks);
        int32_t vals[] = { (int32_t)format, w, h, aw - w, ah - h + 4, 64 };
        CFStringRef keys[] = { kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey,
                               kCVPixelBufferHeightKey, kCVPixelBufferExtendedPixelsRightKey,
                               kCVPixelBufferExtendedPixelsBottomKey, kCVPixelBufferBytesPerRowAlignmentKey };
        for (int i = 0; i < 6; i++) {
            CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &vals[i]);
            CFDictionarySetValue(a, keys[i], n);
            CFRelease(n);
        }
        CFDictionaryRef empty = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(a, kCVPixelBufferIOSurfacePropertiesKey, empty);
        CFRelease(empty);
        CVPixelBufferPoolCreate(NULL, NULL, a, &ctx->pool);
        CFRelease(a);
        ctx->poolW = w; ctx->poolH = h; ctx->poolFormat = format;
    }
    CVPixelBufferPoolRef pool = ctx->pool;
    if (pool) CVPixelBufferPoolRetain(pool);
    pthread_mutex_unlock(&ctx->poolLock);
    return pool;
}

static int aligned64(const void *p) { return ((uintptr_t)p & 63) == 0; }

static int allocBuffer(Dav1dPicture *pic, DGGAV1 *ctx, Backing *b) {
    const int w = pic->p.w, h = pic->p.h;
    const int aw = (w + 127) & ~127, ah = (h + 127) & ~127;
    OSType format = kCVPixelFormatType_420YpCbCr8Planar;
    if (pic->seq_hdr && pic->seq_hdr->color_range) format = kCVPixelFormatType_420YpCbCr8PlanarFullRange;
    CVPixelBufferPoolRef pool = poolFor(ctx, w, h, format);
    if (!pool) return 0;
    CVPixelBufferRef buf = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &buf);
    CVPixelBufferPoolRelease(pool);
    if (!buf) return 0;
    CVPixelBufferLockBaseAddress(buf, 0);
    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(buf, 0);
    uint8_t *u = CVPixelBufferGetBaseAddressOfPlane(buf, 1);
    uint8_t *v = CVPixelBufferGetBaseAddressOfPlane(buf, 2);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
    size_t us = CVPixelBufferGetBytesPerRowOfPlane(buf, 1);
    size_t vs = CVPixelBufferGetBytesPerRowOfPlane(buf, 2);
    if (!y || !u || !v || us != vs || (ys & 63) || (us & 63) || ys < (size_t)aw || us < (size_t)aw / 2 ||
        !aligned64(y) || !aligned64(u) || !aligned64(v)) {
        CVPixelBufferUnlockBaseAddress(buf, 0);
        CVPixelBufferRelease(buf);
        return 0;
    }
    (void)ah;
    pic->data[0] = y; pic->data[1] = u; pic->data[2] = v;
    pic->stride[0] = (ptrdiff_t)ys; pic->stride[1] = (ptrdiff_t)us;
    b->buffer = buf;
    atomic_store(&b->locked, 1);
    return 1;
}

// The same layout dav1d's own allocator uses, for what pixel buffers can't take.
static int allocMemory(Dav1dPicture *pic, Backing *b) {
    const int hbd = pic->p.bpc > 8;
    const int aw = (pic->p.w + 127) & ~127, ah = (pic->p.h + 127) & ~127;
    const int hasChroma = pic->p.layout != DAV1D_PIXEL_LAYOUT_I400;
    const int ssVer = pic->p.layout == DAV1D_PIXEL_LAYOUT_I420;
    const int ssHor = pic->p.layout != DAV1D_PIXEL_LAYOUT_I444;
    ptrdiff_t ys = (ptrdiff_t)aw << hbd;
    ptrdiff_t uvs = hasChroma ? ys >> ssHor : 0;
    if (!(ys & 1023)) ys += DAV1D_PICTURE_ALIGNMENT;
    if (uvs && !(uvs & 1023)) uvs += DAV1D_PICTURE_ALIGNMENT;
    const size_t ySize = (size_t)ys * ah, uvSize = (size_t)uvs * (ah >> ssVer);
    void *mem = NULL;
    if (posix_memalign(&mem, DAV1D_PICTURE_ALIGNMENT, ySize + 2 * uvSize + DAV1D_PICTURE_ALIGNMENT)) return 0;
    uint8_t *base = mem;
    pic->data[0] = base;
    pic->data[1] = hasChroma ? base + ySize : NULL;
    pic->data[2] = hasChroma ? base + ySize + uvSize : NULL;
    pic->stride[0] = ys; pic->stride[1] = uvs;
    b->memory = mem;
    return 1;
}

static int allocPicture(Dav1dPicture *pic, void *cookie) {
    DGGAV1 *ctx = cookie;
    Backing *b = calloc(1, sizeof(Backing));
    if (!b) return DAV1D_ERR(ENOMEM);
    int ok = 0;
    if (ctx->zeroCopy && pic->p.bpc == 8 && pic->p.layout == DAV1D_PIXEL_LAYOUT_I420) ok = allocBuffer(pic, ctx, b);
    if (!ok) ok = allocMemory(pic, b);
    if (!ok) { free(b); return DAV1D_ERR(ENOMEM); }
    pic->allocator_data = b;
    return 0;
}

static void unlockOnce(Backing *b) {
    if (b->buffer && atomic_exchange(&b->locked, 0)) CVPixelBufferUnlockBaseAddress(b->buffer, 0);
}

static void releasePicture(Dav1dPicture *pic, void *cookie) {
    (void)cookie;
    Backing *b = pic->allocator_data;
    if (!b) return;
    unlockOnce(b);
    if (b->buffer) CVPixelBufferRelease(b->buffer);
    free(b->memory);
    free(b);
}

DGGAV1 *dgg_av1_open(int threads, int frameDelay, int zeroCopy) {
    DGGAV1 *ctx = calloc(1, sizeof(DGGAV1));
    if (!ctx) return NULL;
    pthread_mutex_init(&ctx->poolLock, NULL);
    ctx->zeroCopy = zeroCopy;
    Dav1dSettings s;
    dav1d_default_settings(&s);
    s.n_threads = threads;
    s.max_frame_delay = frameDelay;
    // Only the picture that's shown, for the odd stream with spatial layers.
    s.all_layers = 0;
    s.logger.callback = NULL;
    s.allocator.cookie = ctx;
    s.allocator.alloc_picture_callback = allocPicture;
    s.allocator.release_picture_callback = releasePicture;
    if (dav1d_open(&ctx->c, &s) < 0) {
        pthread_mutex_destroy(&ctx->poolLock);
        free(ctx);
        return NULL;
    }
    return ctx;
}

void dgg_av1_drop(DGGAV1 *ctx) {
    if (ctx->hasPic) { dav1d_picture_unref(&ctx->pic); ctx->hasPic = 0; }
}

void dgg_av1_flush(DGGAV1 *ctx) {
    dgg_av1_drop(ctx);
    if (ctx->data.sz) dav1d_data_unref(&ctx->data);
    dav1d_flush(ctx->c);
}

void dgg_av1_close(DGGAV1 *ctx) {
    if (!ctx) return;
    dgg_av1_drop(ctx);
    if (ctx->data.sz) dav1d_data_unref(&ctx->data);
    dav1d_close(&ctx->c);
    if (ctx->pool) CVPixelBufferPoolRelease(ctx->pool);
    pthread_mutex_destroy(&ctx->poolLock);
    free(ctx);
}

int dgg_av1_has_pending(const DGGAV1 *ctx) { return ctx->data.sz > 0; }

int dgg_av1_feed(DGGAV1 *ctx, const uint8_t *buf, size_t len, int64_t timestamp, int64_t duration) {
    if (ctx->data.sz) return DAV1D_ERR(EAGAIN);
    uint8_t *dst = dav1d_data_create(&ctx->data, len);
    if (!dst) return DAV1D_ERR(ENOMEM);
    memcpy(dst, buf, len);
    ctx->data.m.timestamp = timestamp;
    ctx->data.m.duration = duration;
    return 0;
}

int dgg_av1_next(DGGAV1 *ctx, DGGAV1Frame *out) {
    dgg_av1_drop(ctx);
    for (;;) {
        if (ctx->data.sz) {
            int r = dav1d_send_data(ctx->c, &ctx->data);
            if (r < 0 && r != DAV1D_ERR(EAGAIN)) {
                dav1d_data_unref(&ctx->data);
                return r;
            }
        }
        int r = dav1d_get_picture(ctx->c, &ctx->pic);
        if (r == 0) {
            ctx->hasPic = 1;
            const Dav1dSequenceHeader *seq = ctx->pic.seq_hdr;
            const Backing *b = ctx->pic.allocator_data;
            out->width = ctx->pic.p.w;
            out->height = ctx->pic.p.h;
            out->bitDepth = ctx->pic.p.bpc;
            out->layout = ctx->pic.p.layout;
            out->timestamp = ctx->pic.m.timestamp;
            out->duration = ctx->pic.m.duration;
            out->primaries = seq ? seq->pri : 2;
            out->transfer = seq ? seq->trc : 2;
            out->matrix = seq ? seq->mtrx : 2;
            out->fullRange = seq ? seq->color_range : 0;
            out->zeroCopy = b && b->buffer;
            return 1;
        }
        if (r != DAV1D_ERR(EAGAIN)) return r;
        if (!ctx->data.sz) return 0;
    }
}

CVPixelBufferRef dgg_av1_take_buffer(DGGAV1 *ctx) {
    if (!ctx->hasPic) return NULL;
    Backing *b = ctx->pic.allocator_data;
    if (!b || !b->buffer) return NULL;
    // Finished: dav1d only reads it from here on, as a reference for later
    // frames, so the display can have it.
    unlockOnce(b);
    CVPixelBufferRef out = CVPixelBufferRetain(b->buffer);
    dgg_av1_drop(ctx);
    return out;
}

void dgg_av1_copy_nv12(DGGAV1 *ctx, uint8_t *y, ptrdiff_t yStride, uint8_t *uv, ptrdiff_t uvStride) {
    if (!ctx->hasPic) return;
    const Dav1dPicture *p = &ctx->pic;
    const int w = p->p.w, h = p->p.h;
    const uint8_t *sy = p->data[0];
    for (int row = 0; row < h; row++)
        memcpy(y + row * yStride, sy + row * p->stride[0], (size_t)w);
    const int cw = (w + 1) / 2, ch = (h + 1) / 2;
    const uint8_t *su = p->data[1], *sv = p->data[2];
    for (int row = 0; row < ch; row++) {
        const uint8_t *u = su + row * p->stride[1], *v = sv + row * p->stride[1];
        uint8_t *d = uv + row * uvStride;
        for (int x = 0; x < cw; x++) { d[2 * x] = u[x]; d[2 * x + 1] = v[x]; }
    }
    dgg_av1_drop(ctx);
}

void dgg_av1_copy_p010(DGGAV1 *ctx, uint8_t *y, ptrdiff_t yStride, uint8_t *uv, ptrdiff_t uvStride) {
    if (!ctx->hasPic) return;
    const Dav1dPicture *p = &ctx->pic;
    const int w = p->p.w, h = p->p.h;
    for (int row = 0; row < h; row++) {
        const uint16_t *s = (const uint16_t *)((const uint8_t *)p->data[0] + row * p->stride[0]);
        uint16_t *d = (uint16_t *)(y + row * yStride);
        for (int x = 0; x < w; x++) d[x] = (uint16_t)(s[x] << 6);
    }
    const int cw = (w + 1) / 2, ch = (h + 1) / 2;
    for (int row = 0; row < ch; row++) {
        const uint16_t *u = (const uint16_t *)((const uint8_t *)p->data[1] + row * p->stride[1]);
        const uint16_t *v = (const uint16_t *)((const uint8_t *)p->data[2] + row * p->stride[1]);
        uint16_t *d = (uint16_t *)(uv + row * uvStride);
        for (int x = 0; x < cw; x++) { d[2 * x] = (uint16_t)(u[x] << 6); d[2 * x + 1] = (uint16_t)(v[x] << 6); }
    }
    dgg_av1_drop(ctx);
}

#include "dav1d_glue.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>

struct DGGAV1 {
    Dav1dContext *c;
    Dav1dData data;
    Dav1dPicture pic;
    int hasPic;
};

DGGAV1 *dgg_av1_open(int threads) {
    Dav1dSettings s;
    dav1d_default_settings(&s);
    s.n_threads = threads;
    s.logger.callback = NULL;
    DGGAV1 *ctx = calloc(1, sizeof(DGGAV1));
    if (!ctx) return NULL;
    if (dav1d_open(&ctx->c, &s) < 0) { free(ctx); return NULL; }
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
            return 1;
        }
        if (r != DAV1D_ERR(EAGAIN)) return r;
        if (!ctx->data.sz) return 0;
    }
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

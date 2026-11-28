// A small layer over dav1d for Swift: send/receive in one call each, with
// pictures decoded straight into CVPixelBuffers where CoreVideo has a matching
// layout, and copied into one where it doesn't.
#ifndef DAV1D_GLUE_H
#define DAV1D_GLUE_H

#include <stddef.h>
#include <stdint.h>
#include <CoreVideo/CoreVideo.h>
#include "dav1d/dav1d.h"

typedef struct DGGAV1 DGGAV1;

typedef struct {
    int width, height;
    /// 8 or 10.
    int bitDepth;
    /// 0 = 4:0:0, 1 = 4:2:0, 2 = 4:2:2, 3 = 4:4:4 (Dav1dPixelLayout).
    int layout;
    int64_t timestamp;
    int64_t duration;
    int primaries, transfer, matrix, fullRange;
    /// The picture was decoded straight into a CVPixelBuffer: take it with
    /// `dgg_av1_take_buffer`, no copy needed.
    int zeroCopy;
} DGGAV1Frame;

/// threads 0 lets dav1d pick from the core count; frameDelay 0 lets it pick
/// how many frames to decode at once. With zeroCopy, 8-bit 4:2:0 pictures are
/// decoded straight into CVPixelBuffers (three-plane, from a pool); anything
/// else goes into plain memory, to be copied out.
DGGAV1 *dgg_av1_open(int threads, int frameDelay, int zeroCopy);
void dgg_av1_close(DGGAV1 *ctx);
/// Drops everything in flight, for a jump in the stream.
void dgg_av1_flush(DGGAV1 *ctx);
/// Whether there's still input waiting to go in: feed only when this is 0.
int dgg_av1_has_pending(const DGGAV1 *ctx);
/// Copies one sample in. Returns 0, or a negative error.
int dgg_av1_feed(DGGAV1 *ctx, const uint8_t *buf, size_t len, int64_t timestamp, int64_t duration);
/// 1 with a picture described in `out` (copy it with one of the copy calls),
/// 0 if it needs more input, negative on a decode error.
int dgg_av1_next(DGGAV1 *ctx, DGGAV1Frame *out);
/// Copies the picture `next` returned into NV12 (8-bit) planes and lets it go.
/// Only 4:2:0.
void dgg_av1_copy_nv12(DGGAV1 *ctx, uint8_t *y, ptrdiff_t yStride, uint8_t *uv, ptrdiff_t uvStride);
/// The same for 10-bit, into P010 (16-bit words, value in the top 10 bits).
void dgg_av1_copy_p010(DGGAV1 *ctx, uint8_t *y, ptrdiff_t yStride, uint8_t *uv, ptrdiff_t uvStride);
/// For a `zeroCopy` picture: its buffer, retained, and the picture let go.
CVPixelBufferRef dgg_av1_take_buffer(DGGAV1 *ctx) CF_RETURNS_RETAINED;
/// Lets go of the picture without copying it.
void dgg_av1_drop(DGGAV1 *ctx);

#endif

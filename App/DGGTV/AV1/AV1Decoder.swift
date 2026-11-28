import CoreMedia
import CoreVideo
import Dav1dKit

/// AV1 in software, with VideoLAN's dav1d, for Apple TVs that have no AV1
/// hardware. Pictures come out as `CVPixelBuffer`s ready to show.
/// Not thread safe: use from one queue.
final class AV1Decoder {
    struct Picture {
        let buffer: CVPixelBuffer
        /// In the track's timescale, as fed in.
        let time: Int64
        let duration: Int64
    }

    enum DecodeError: Error { case open, decode(Int32), unsupported(String) }

    /// Decode straight into the three-plane pixel buffers the display shows,
    /// saving a 3 MB copy per picture (about 3 ms each on an M2, more on an
    /// A12). Shown fine in the simulator. If a real TV shows sound but no
    /// picture, set this false: pictures are then copied into the two-plane
    /// layout every Apple display path takes.
    static let zeroCopy = true

    private let ctx: OpaquePointer
    private var pool: CVPixelBufferPool?
    private var poolKey: (Int, Int, OSType) = (0, 0, 0)

    /// One thread per core: on an A12, 2 fast and 4 efficiency cores. dav1d
    /// shares them between frames and the tiles inside each frame; the frame
    /// delay is how many frames it may have on the go at once, which is what
    /// keeps the slower cores busy (dav1d's own pick for 6 threads is 3).
    init(threads: Int = ProcessInfo.processInfo.activeProcessorCount, frameDelay: Int = 0,
         zeroCopy: Bool = AV1Decoder.zeroCopy) throws {
        guard let ctx = dgg_av1_open(Int32(threads), Int32(frameDelay), zeroCopy ? 1 : 0) else {
            throw DecodeError.open
        }
        self.ctx = ctx
    }

    deinit { dgg_av1_close(ctx) }

    var wantsInput: Bool { dgg_av1_has_pending(ctx) == 0 }

    func feed(_ data: Data, time: Int64, duration: Int64) throws {
        let r = data.withUnsafeBytes { raw in
            dgg_av1_feed(ctx, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, time, duration)
        }
        if r < 0 { throw DecodeError.decode(r) }
    }

    func flush() { dgg_av1_flush(ctx) }

    /// The next picture, or nil if it needs more input first.
    func next() throws -> Picture? {
        var f = DGGAV1Frame()
        let r = dgg_av1_next(ctx, &f)
        if r < 0 { throw DecodeError.decode(r) }
        guard r == 1 else { return nil }
        // 8-bit 4:2:0, which is what streams send: decoded straight into a
        // pixel buffer the display can show, so nothing to copy.
        if f.zeroCopy != 0, let buffer = dgg_av1_take_buffer(ctx) {
            tagColour(buffer, f)
            return Picture(buffer: buffer, time: f.timestamp, duration: f.duration)
        }
        guard f.layout == 1, f.bitDepth == 8 || f.bitDepth == 10 else {
            dgg_av1_drop(ctx)
            throw DecodeError.unsupported("layout \(f.layout), \(f.bitDepth)-bit")
        }
        let format = f.bitDepth == 8
            ? (f.fullRange != 0 ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            : (f.fullRange != 0 ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                                : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        guard let buffer = makeBuffer(Int(f.width), Int(f.height), format) else {
            dgg_av1_drop(ctx)
            return nil
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        if f.bitDepth == 8 {
            dgg_av1_copy_nv12(ctx, y, ys, uv, uvs)
        } else {
            dgg_av1_copy_p010(ctx, y, ys, uv, uvs)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        tagColour(buffer, f)
        return Picture(buffer: buffer, time: f.timestamp, duration: f.duration)
    }

    private func makeBuffer(_ w: Int, _ h: Int, _ format: OSType) -> CVPixelBuffer? {
        if pool == nil || poolKey != (w, h, format) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
            pool = p
            poolKey = (w, h, format)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        return out
    }

    /// AV1's colour codes are the same numbers as H.273, which CoreVideo reads.
    private func tagColour(_ b: CVPixelBuffer, _ f: DGGAV1Frame) {
        // 2 means unspecified; streams almost always mean BT.709 then.
        let pri = f.primaries == 2 ? 1 : f.primaries
        let trc = f.transfer == 2 ? 1 : f.transfer
        let mtx = f.matrix == 2 ? 1 : f.matrix
        if let v = CVColorPrimariesGetStringForIntegerCodePoint(Int32(pri)) {
            CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, v.takeUnretainedValue(), .shouldPropagate)
        }
        if let v = CVTransferFunctionGetStringForIntegerCodePoint(Int32(trc)) {
            CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, v.takeUnretainedValue(), .shouldPropagate)
        }
        if let v = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(mtx)) {
            CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, v.takeUnretainedValue(), .shouldPropagate)
        }
    }
}



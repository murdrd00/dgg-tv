import AVFoundation
import CoreVideo

/// Finds black bars burned into a stream: a 4:3 show sent as 16:9 has them
/// down both sides, a film has them top and bottom, and beside pinned chat a
/// stream can have both. `crop` is the picture inside them, as a fraction of
/// the frame, for the view to zoom to.
///
/// A frame is looked at every 2 seconds, a sparse grid of pixels, so it costs
/// next to nothing. Bars are taken as matching pairs, the thinner of each, so
/// a subtitle in the bottom bar doesn't pull the picture off centre. A change
/// has to hold for three looks in a row (6 seconds) before it's used, and a
/// dark scene or fade says nothing, so the picture doesn't pump.
@MainActor
final class BarDetector {
    private(set) var crop: CGRect?
    var onChange: () -> Void = {}

    private weak var player: AVPlayer?
    private var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var timer: Timer?
    private var candidate: CGRect?
    private var agreeing = 0

    func watch(_ player: AVPlayer?, enabled: Bool) {
        let player = enabled ? player : nil
        guard player !== self.player || (player != nil) != (timer != nil) else { return }
        self.player = player
        timer?.invalidate()
        timer = nil
        detach()
        set(nil)
        guard player != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
    }

    private func detach() {
        if let output, let item { item.remove(output) }
        output = nil
        item = nil
        candidate = nil
        agreeing = 0
    }

    private func set(_ new: CGRect?) {
        guard new != crop else { return }
        crop = new
        onChange()
    }

    private func look() {
        guard let current = player?.currentItem else { detach(); set(nil); return }
        if current !== item {
            // A new stream starts full frame and looks again.
            detach()
            set(nil)
            let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            current.add(o)
            item = current
            output = o
            return
        }
        guard let output, player?.timeControlStatus == .playing else { return }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
              let found = Self.picture(in: buffer) else { return }
        // Bars under 3% a side aren't worth zooming for.
        let next: CGRect? = found.width > 0.94 && found.height > 0.94 ? nil : found
        if Self.same(next, candidate) {
            agreeing += 1
        } else {
            candidate = next
            agreeing = 1
        }
        // Zooming further in waits longer: the dark top and bottom of a night
        // scene can pass for bars for a few seconds, real bars don't leave.
        let deeper = Self.area(next) < Self.area(crop) - 0.01
        guard agreeing >= (deeper ? 5 : 3), !Self.same(next, crop) else { return }
        set(next)
    }

    private static func area(_ r: CGRect?) -> CGFloat { r.map { $0.width * $0.height } ?? 1 }

    private static func same(_ a: CGRect?, _ b: CGRect?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a.minX - b.minX) < 0.015 && abs(a.minY - b.minY) < 0.015
            && abs(a.width - b.width) < 0.03 && abs(a.height - b.height) < 0.03
    }

    /// The picture's extent in a frame, or nil when the frame is too dark to tell.
    nonisolated static func picture(in buffer: CVPixelBuffer) -> CGRect? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 32, h > 32 else { return nil }
        let px = base.assumingMemoryBound(to: UInt8.self)
        let step = max(2, min(w, h) / 180)
        func lit(_ x: Int, _ y: Int) -> Bool {
            let p = px + y * stride + x * 4
            return max(p[0], p[1], p[2]) > 40
        }
        // A line counts as picture once a few percent of it is lit.
        func rowLit(_ y: Int) -> Bool {
            var n = 0, total = 0
            for x in Swift.stride(from: 0, to: w, by: step) { total += 1; if lit(x, y) { n += 1 } }
            return n * 50 > total
        }
        func colLit(_ x: Int) -> Bool {
            var n = 0, total = 0
            for y in Swift.stride(from: 0, to: h, by: step) { total += 1; if lit(x, y) { n += 1 } }
            return n * 50 > total
        }
        var top = 0, bottom = h - 1, left = 0, right = w - 1
        while top < h / 2, !rowLit(top) { top += step }
        while bottom > h / 2, !rowLit(bottom) { bottom -= step }
        while left < w / 2, !colLit(left) { left += step }
        while right > w / 2, !colLit(right) { right -= step }
        // Nearly all dark: a fade or a night scene, which says nothing.
        if top >= h / 2 || left >= w / 2 { return nil }
        // Matching pairs, the thinner of each.
        var vBar = min(top, h - 1 - bottom), hBar = min(left, w - 1 - right)
        // Thin "bars" are usually just a dark edge of the scene.
        if vBar * 25 < h { vBar = 0 }
        if hBar * 25 < w { hBar = 0 }
        let rect = CGRect(x: CGFloat(hBar) / CGFloat(w), y: CGFloat(vBar) / CGFloat(h),
                          width: CGFloat(w - 2 * hBar) / CGFloat(w), height: CGFloat(h - 2 * vBar) / CGFloat(h))
        // Very little left means a mostly dark frame, not bars.
        return rect.width * rect.height < 0.3 ? nil : rect
    }
}

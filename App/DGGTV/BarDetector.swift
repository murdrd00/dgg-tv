import AVFoundation
import CoreVideo

/// Finds black bars burned into a stream: a 4:3 show sent as 16:9 has them
/// down both sides, a film has them top and bottom, and beside pinned chat a
/// stream can have both. `crop` is the picture inside them, as a fraction of
/// the frame, for the view to zoom to.
///
/// A frame is looked at every 2 seconds, a sparse grid of pixels, so it costs
/// next to nothing. Bars are taken as matching pairs, the thinner of each, so
/// a subtitle in the bottom bar doesn't pull the picture off centre.
///
/// A dark scene can only make the picture look smaller, its own dark edges
/// passing for bars, never bigger. So the picture used is the largest seen
/// in the last minute: a brighter frame widens it at once, and it narrows
/// only once a whole minute has looked smaller, as when the show itself
/// changes shape. Without that, a dark scene pumped the zoom, and beside
/// chat that fits itself to the picture, the chat.
@MainActor
final class BarDetector {
    private(set) var crop: CGRect?
    var onChange: () -> Void = {}

    private weak var player: AVPlayer?
    /// Or, for AV1 played in software, that player's pictures.
    private weak var av1: AV1Player?
    private var av1Stream = -1
    /// The size of the last picture looked at, for placing it.
    private(set) var frameSize: CGSize = .zero
    private var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var timer: Timer?
    /// The picture found by each recent look, newest last.
    private var recent: [CGRect] = []
    private static let window = 30   // looks, 2 seconds apart
    private static let firstLooks = 3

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

    func watch(av1 player: AV1Player?, enabled: Bool) {
        let player = enabled ? player : nil
        guard player !== av1 || (player != nil) != (timer != nil) else { return }
        av1 = player
        timer?.invalidate()
        timer = nil
        detach()
        set(nil)
        guard player != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookAtAV1() }
        }
    }

    private func lookAtAV1() {
        guard let av1, av1.isPlaying else {
            if av1?.isPlaying == false, crop != nil { detach(); set(nil) }
            return
        }
        if av1.stream != av1Stream {
            // A new stream starts full frame and looks again.
            av1Stream = av1.stream
            detach()
            set(nil)
            _ = av1.takeFrame()
            return
        }
        guard let buffer = av1.takeFrame(), let found = Self.picture(in: buffer) else { return }
        frameSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        consider(found)
    }

    private func detach() {
        if let output, let item { item.remove(output) }
        output = nil
        item = nil
        recent = []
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
        frameSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        consider(found)
    }

    private func consider(_ found: CGRect) {
        recent.append(found)
        if recent.count > Self.window { recent.removeFirst() }
        guard recent.count >= Self.firstLooks else { return }
        // The largest picture seen lately: both pairs of bars are centred, so
        // that's the widest width and the tallest height.
        let w = recent.map(\.width).max() ?? 1, h = recent.map(\.height).max() ?? 1
        let largest = CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
        let next: CGRect? = w > 0.99 && h > 0.99 ? nil : largest
        guard !Self.same(next, crop) else { return }
        // Narrowing waits for a full window of smaller looks; widening doesn't.
        let narrower = Self.area(next) < Self.area(crop)
        if narrower, crop != nil, recent.count < Self.window { return }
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
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w > 32, h > 32 else { return nil }
        // AVPlayer's pictures come as colour (BGRA). AV1's come as YUV, whose
        // first plane is brightness alone: a byte a pixel, or two for 10-bit,
        // where the high byte is the 8-bit equivalent.
        let planar = CVPixelBufferIsPlanar(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
                                : CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let lumaBytes = planar && stride >= w * 2 ? 2 : 1
        let px = base.assumingMemoryBound(to: UInt8.self)
        let step = max(2, min(w, h) / 180)
        func lit(_ x: Int, _ y: Int) -> Bool {
            if planar {
                // Black is 16 in video range, so 40 is the same line as below.
                return px[y * stride + x * lumaBytes + (lumaBytes - 1)] > 40
            }
            let p = px + y * stride + x * 4
            return max(p[0], p[1], p[2]) > 40
        }
        // A line counts as picture once a fifth of it is lit. Streams put text
        // in the bars (a title, a clock), and at a few percent a line of it
        // passed for picture; real picture lines run well over half lit. A
        // dark scene reading as bars is covered by taking the largest picture
        // of the last minute.
        func black(_ x: Int, _ y: Int) -> Bool {
            if planar { return px[y * stride + x * lumaBytes + (lumaBytes - 1)] <= 32 }
            let p = px + y * stride + x * 4
            return max(p[0], p[1], p[2]) <= 24
        }
        // Or a line is bar if most of it is pure black end to end, even with
        // something bright over the rest: a webcam laid over the corner of a
        // bar (Destiny streaming from a laptop) lights well over a fifth of
        // that edge. Taken as five stretches, three of them solid black. A
        // dark scene is rarely solid black along that much of a line.
        func isBar(_ points: [(Int, Int)], mostlyBlack: Bool = false) -> Bool {
            let n = points.count
            guard n > 0 else { return true }
            var litCount = 0
            for (x, y) in points where lit(x, y) { litCount += 1 }
            if litCount * 5 <= n { return true }
            // Or, for a row, most of it pure black, whatever sits on the rest: captions
            // over the bottom bar (kiloss's films), with the clock beside
            // them, light a third of the line or more. Picture is rarely
            // pure black along most of a line, and when a dark scene is,
            // the largest picture of the last minute covers it.
            // Not for columns: down a film's side, its own top and bottom
            // bars are already a quarter of the way there.
            if mostlyBlack {
                var blackCount = 0
                for (x, y) in points where black(x, y) { blackCount += 1 }
                if blackCount * 5 >= n * 3 { return true }
            }
            var solid = 0
            for band in 0..<5 {
                let part = points[(band * n / 5)..<((band + 1) * n / 5)]
                var dark = 0
                for (x, y) in part where black(x, y) { dark += 1 }
                if !part.isEmpty, dark * 100 >= part.count * 95 { solid += 1 }
            }
            return solid >= 3
        }
        func rowBar(_ y: Int) -> Bool {
            isBar(Swift.stride(from: 0, to: w, by: step).map { ($0, y) }, mostlyBlack: true)
        }
        func colBar(_ x: Int) -> Bool {
            isBar(Swift.stride(from: 0, to: h, by: step).map { (x, $0) })
        }
        var top = 0, bottom = h - 1, left = 0, right = w - 1
        while top < h / 2, rowBar(top) { top += step }
        while bottom > h / 2, rowBar(bottom) { bottom -= step }
        while left < w / 2, colBar(left) { left += step }
        while right > w / 2, colBar(right) { right -= step }
        // Nearly all dark: a fade or a night scene, which says nothing.
        if top >= h / 2 || left >= w / 2 { return nil }
        // Matching pairs, the thinner of each.
        var vBar = min(top, h - 1 - bottom), hBar = min(left, w - 1 - right)
        // Any real bar counts, however thin (kiloss sends 3% a side, Destiny's
        // laptop 2%). Only a sliver under half a percent is left alone, as
        // the soft edge some encoders leave. A scene's dark edge passing for
        // bars is covered by taking the largest picture of the last minute.
        if vBar * 200 < h { vBar = 0 }
        if hBar * 200 < w { hBar = 0 }
        let rect = CGRect(x: CGFloat(hBar) / CGFloat(w), y: CGFloat(vBar) / CGFloat(h),
                          width: CGFloat(w - 2 * hBar) / CGFloat(w), height: CGFloat(h - 2 * vBar) / CGFloat(h))
        // Very little left means a mostly dark frame, not bars.
        return rect.width * rect.height < 0.3 ? nil : rect
    }
}

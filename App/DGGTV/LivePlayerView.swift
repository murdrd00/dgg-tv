import SwiftUI
import AVKit

/// A bare video surface: no scrubber, no transport controls, no Now Playing UI.
///
/// `VideoPlayer` always brings AVKit's playback controls, which are meaningless
/// for a live stream — there is nothing to seek to. This wraps an
/// `AVPlayerLayer` directly so the picture is all you get.
struct LivePlayerView: UIViewRepresentable {

    let player: AVPlayer
    /// Zoom past black bars burned into the stream, like 4:3 sent as 16:9.
    var cropsBars = false
    /// The crop, and the shape of the picture inside it (width / height).
    var onCrop: (CGRect?, CGFloat?, Bool) -> Void = { _, _, _ in }
    /// Whether a frame is actually ready to show. "Playing" can come first,
    /// and swapping to a player at that point shows nothing.
    var onDisplayReady: (Bool) -> Void = { _ in }

    final class Surface: UIView {
        let playerLayer = AVPlayerLayer()
        var onDisplayReady: (Bool) -> Void = { _ in }
        var onCrop: (CGRect?, CGFloat?, Bool) -> Void = { _, _, _ in }
        private var readyObserver: NSKeyValueObservation?
        let bars = BarDetector()

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.addSublayer(playerLayer)
            clipsToBounds = true
            bars.onChange = { [weak self] in
                guard let self else { return }
                placeVideo(animated: true)
                var shape: CGFloat?
                if let crop = bars.crop, let size = playerLayer.player?.currentItem?.presentationSize,
                   size.height > 0, crop.height > 0 {
                    shape = (size.width * crop.width) / (size.height * crop.height)
                }
                onCrop(bars.crop, shape, bars.settled)
            }
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            placeVideo(animated: false)
        }

        /// The whole frame, or with bars found, the picture inside them fitted
        /// to the view and the bars pushed out past its edges.
        private func placeVideo(animated: Bool) {
            var frame = bounds
            if let crop = bars.crop, let size = playerLayer.player?.currentItem?.presentationSize,
               size.width > 0, size.height > 0, bounds.width > 0 {
                let content = CGSize(width: size.width * crop.width, height: size.height * crop.height)
                let fit = min(bounds.width / content.width, bounds.height / content.height)
                let full = CGSize(width: size.width * fit, height: size.height * fit)
                frame = CGRect(x: bounds.midX - (crop.midX * full.width),
                               y: bounds.midY - (crop.midY * full.height),
                               width: full.width, height: full.height)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            CATransaction.setAnimationDuration(0.6)
            playerLayer.frame = frame
            CATransaction.commit()
        }

        func watchReadiness() {
            readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] l, _ in
                let ready = l.isReadyForDisplay
                DispatchQueue.main.async { self?.onDisplayReady(ready) }
            }
        }
    }

    func makeUIView(context: Context) -> Surface {
        let v = Surface()
        // Clear, so the background shows until the first frame arrives.
        v.backgroundColor = .clear
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.onDisplayReady = onDisplayReady
        v.onCrop = onCrop
        v.watchReadiness()
        v.bars.watch(player, enabled: cropsBars)
        return v
    }

    func updateUIView(_ v: Surface, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        v.onDisplayReady = onDisplayReady
        v.onCrop = onCrop
        v.bars.watch(player, enabled: cropsBars)
    }

    static func dismantleUIView(_ v: Surface, coordinator: ()) {
        v.bars.watch(nil, enabled: false)
    }
}

/// How far behind live the picture is, like an FPS counter.
///
/// `currentDate()` is the wall-clock time of the frame on screen, taken from
/// the stream's `EXT-X-PROGRAM-DATE-TIME` tags, so this is real delay rather
/// than distance from the end of the playlist. Hidden while buffering, when
/// the playhead isn't moving and the figure means nothing, and for a stream
/// without those tags.
struct LatencyBadge: View {
    let player: AVPlayer

    // Held in state so chat redraws of the parent don't restart the timer.
    @State private var tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var label: String?

    var body: some View {
        ZStack {
            if let label {
                Text(label)
                    // Reads like the connected count at the top of chat.
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 22)
                    // The embed bar's height, so the two read as one row.
                    .frame(height: 68)
                    .glassPanel(cornerRadius: 999)
            }
        }
            .onReceive(tick) { now in
                guard player.timeControlStatus == .playing,
                      let frame = player.currentItem?.currentDate() else {
                    label = nil
                    return
                }
                label = String(format: "%.1fs", max(0, now.timeIntervalSince(frame)))
            }
    }
}

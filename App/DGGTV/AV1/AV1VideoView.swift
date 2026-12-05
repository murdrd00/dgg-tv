import SwiftUI
import AVFoundation

/// Where an `AV1Player`'s pictures show. Sits in the same place as the
/// AVPlayer's surface for that slot, and is empty unless an AV1 stream plays.
struct AV1VideoView: UIViewRepresentable {
    let player: AV1Player
    /// As `LivePlayerView`: zoom past black bars built into the stream.
    var cropsBars = false
    var onCrop: (CGRect?, CGFloat?, Bool) -> Void = { _, _, _ in }

    final class Surface: UIView {
        var hosted: CALayer?
        let bars = BarDetector()
        var onCrop: (CGRect?, CGFloat?, Bool) -> Void = { _, _, _ in }

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            bars.onChange = { [weak self] in
                guard let self else { return }
                place(animated: true)
                let size = bars.frameSize
                var shape: CGFloat?
                if let crop = bars.crop, size.height > 0, crop.height > 0 {
                    shape = (size.width * crop.width) / (size.height * crop.height)
                }
                onCrop(bars.crop, shape, bars.settled)
            }
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            place(animated: false)
        }

        /// The same placement as `LivePlayerView`'s.
        private func place(animated: Bool) {
            var frame = bounds
            let size = bars.frameSize
            if let crop = bars.crop, size.width > 0, size.height > 0, bounds.width > 0 {
                let content = CGSize(width: size.width * crop.width, height: size.height * crop.height)
                let fit = min(bounds.width / content.width, bounds.height / content.height)
                let full = CGSize(width: size.width * fit, height: size.height * fit)
                frame = CGRect(x: bounds.midX - crop.midX * full.width,
                               y: bounds.midY - crop.midY * full.height,
                               width: full.width, height: full.height)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            CATransaction.setAnimationDuration(0.6)
            hosted?.frame = frame
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let v = Surface()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.layer.addSublayer(player.displayLayer)
        v.hosted = player.displayLayer
        v.onCrop = onCrop
        v.bars.watch(av1: player, enabled: cropsBars)
        return v
    }

    func updateUIView(_ v: Surface, context: Context) {
        v.onCrop = onCrop
        v.bars.watch(av1: player, enabled: cropsBars)
    }

    static func dismantleUIView(_ v: Surface, coordinator: ()) {
        v.bars.watch(av1: nil, enabled: false)
    }
}

import SwiftUI
import AVFoundation

/// Where an `AV1Player`'s pictures show. Sits in the same place as the
/// AVPlayer's surface for that slot, and is empty unless an AV1 stream plays.
struct AV1VideoView: UIViewRepresentable {
    let player: AV1Player

    final class Surface: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let v = Surface()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.layer.addSublayer(player.displayLayer)
        v.hosted = player.displayLayer
        return v
    }

    func updateUIView(_ v: Surface, context: Context) {}
}

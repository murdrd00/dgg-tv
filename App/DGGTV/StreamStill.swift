import AVFoundation
import CoreImage
import UIKit

/// A still taken from the stream itself, for a Home row the site sends no
/// picture for. Linkers has none to give, so its rows sat on a blank tile.
/// Plays the stream silently and out of sight until one frame arrives, then
/// keeps that frame small on disk, where the row's image loads it from.
@MainActor
enum StreamStill {
    private static let context = CIContext()

    static func take(_ url: URL, token: String) async -> URL? {
        let item = AVPlayerItem(url: url)
        // The lowest quality, and only what it takes to show a frame.
        item.preferredPeakBitRate = 1
        item.preferredForwardBufferDuration = 1
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        defer { player.pause(); player.replaceCurrentItem(with: nil) }

        let deadline = Date().addingTimeInterval(20)
        var buffer: CVPixelBuffer?
        while buffer == nil, item.status != .failed, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            let now = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: now) {
                buffer = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil)
            }
        }
        guard let buffer else { return nil }

        // The row shows it at 192 by 108; twice that is plenty for a TV.
        var image = CIImage(cvPixelBuffer: buffer)
        let scale = 384 / max(image.extent.width, 1)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(image, from: image.extent),
              let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8)
        else { return nil }

        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stills", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A new name each time, so the row sees a new address and loads it.
        let safe = token.replacingOccurrences(of: "/", with: "_")
        let old = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in old where f.lastPathComponent.hasPrefix(safe + "-") { try? FileManager.default.removeItem(at: f) }
        let file = dir.appendingPathComponent("\(safe)-\(Int(Date().timeIntervalSince1970)).jpg")
        guard (try? jpeg.write(to: file)) != nil else { return nil }
        return file
    }
}

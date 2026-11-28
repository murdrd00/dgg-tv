import Foundation
import VideoToolbox

/// What a stream is encoded in, for saying why one won't play.
///
/// AngelThump passes on whatever the streamer sends. Sent as AV1, it still
/// labels the stream H.264 (`avc1`) in its playlist, so the only way to tell
/// is the video's own setup chunk (`init.mp4`), which names its codec.
public enum StreamFormat {
    /// AV1 plays only where there's hardware for it (iPhone 15 Pro and later,
    /// M3 Macs); Apple has no software decoder for it.
    public static var deviceDecodesAV1: Bool {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    }

    /// Follows the master playlist to the first rendition's setup chunk and
    /// looks for AV1's sample entry, `av01`. False if anything can't be read.
    public static func isAV1(master: URL) async -> Bool {
        guard let masterText = await text(master),
              let mediaLine = masterText.components(separatedBy: "\n")
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              let media = URL(string: mediaLine, relativeTo: master)?.absoluteURL,
              let mediaText = await text(media),
              let map = mediaText.components(separatedBy: "\n").first(where: { $0.hasPrefix("#EXT-X-MAP") }),
              let a = map.range(of: "URI=\""),
              let b = map[a.upperBound...].firstIndex(of: "\""),
              let initURL = URL(string: String(map[a.upperBound..<b]), relativeTo: media)?.absoluteURL,
              let (data, response) = try? await URLSession.shared.data(from: initURL),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return data.range(of: Data("av01".utf8)) != nil
    }

    private static func text(_ url: URL) async -> String? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

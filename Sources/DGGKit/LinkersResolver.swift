import Foundation

/// linkers.ooo, a streaming site destiny.gg embeds as `#linkers/<channel>`.
/// Its own player asks one public endpoint for the channel, which answers with
/// a plain HLS address once the stream is live.
enum LinkersResolver {
    private struct Bootstrap: Decodable {
        struct Channel: Decodable {
            struct Playback: Decodable { let url: String?; let `protocol`: String? }
            let state: String?
            let title: String?
            let playback: Playback?
        }
        let channel: Channel?
    }

    /// The site counts viewers by this, so it stays the same between launches.
    private static let viewer: String = {
        let key = "linkers.viewer"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    private static func channel(_ name: String) async throws -> Bootstrap.Channel {
        var parts = URLComponents(string: "https://linkers.ooo/streaming/api/v1/bootstrap")!
        parts.queryItems = [URLQueryItem(name: "viewer", value: viewer),
                            URLQueryItem(name: "channel", value: name)]
        var req = Gleep.request(parts.url!)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw ResolveError.badResponse("linkers \(code)") }
        guard let channel = try JSONDecoder().decode(Bootstrap.self, from: data).channel
        else { throw ResolveError.offline }
        return channel
    }

    static func playbackURL(channel name: String) async throws -> URL {
        let c = try await channel(name)
        guard c.state == "live", let raw = c.playback?.url, let url = URL(string: raw)
        else { throw ResolveError.offline }
        return url
    }

    static func status(channel name: String) async -> StreamStatus {
        guard let c = try? await channel(name) else { return StreamStatus() }
        return StreamStatus(live: c.state == "live", title: c.title)
    }
}

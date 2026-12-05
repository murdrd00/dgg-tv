import Foundation

/// AngelThump's stream servers. Its playlist names one, and now and then that
/// one stops answering while the others still serve the stream (sfo1 did, for
/// kiloss). Any of them serves any stream at the same path, so a dead one is
/// swapped for whichever answers fastest.
public enum AngelThumpEdges {
    public static let hosts = ["nyc1", "sfo1", "ams1", "fra1", "sgp1"].map { "\($0).angelthump.com" }

    /// A stream server, as opposed to vigor, api and the rest.
    public static func isEdge(_ url: URL) -> Bool {
        hosts.contains(url.host?.lowercased() ?? "")
    }

    public static func on(_ host: String, _ url: URL) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.host = host
        return c?.url ?? url
    }

    /// The media playlist from the first server to answer, as the URL and its
    /// text. Nil when none do.
    public static func fastest(for media: URL, excluding: Set<String> = [],
                               timeout: TimeInterval = 4) async -> (URL, String)? {
        await withTaskGroup(of: (URL, String)?.self) { group in
            for host in hosts where !excluding.contains(host) {
                let url = on(host, media)
                group.addTask { await fetch(url, timeout: timeout).map { (url, $0) } }
            }
            for await result in group {
                if let result { group.cancelAll(); return result }
            }
            return nil
        }
    }

    /// A playlist's text, or nil if it doesn't come back in time.
    public static func fetch(_ url: URL, timeout: TimeInterval) async -> String? {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(Gleep.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8), text.hasPrefix("#EXTM3U") else { return nil }
        return text
    }

    /// For the player's master playlist: itself if the server it names
    /// answers, otherwise the media playlist on one that does. Players and
    /// checks that read the master take a media playlist just the same.
    public static func working(master: URL) async -> URL {
        guard let text = await fetch(master, timeout: 6),
              let line = text.components(separatedBy: "\n")
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              let media = URL(string: line, relativeTo: master)?.absoluteURL,
              isEdge(media) else { return master }
        if await fetch(media, timeout: 3) != nil { return master }
        return await fastest(for: media, excluding: [media.host?.lowercased() ?? ""])?.0 ?? master
    }

    /// The media playlist a playlist leads to: the first one a master names,
    /// or the playlist itself if it already is one.
    public static func mediaLine(in text: String) -> String? {
        guard text.contains("#EXT-X-STREAM-INF") else { return nil }
        return text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}

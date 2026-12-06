import Foundation

/// Messages naming someone, from polecat.me's chat logger, as Glorp's
/// mentions screen reads them: back to December 2025, no sign-in. It allows
/// 60 requests a minute; once it says that's used up, nothing more is asked
/// until it has refilled.
public enum Mentions {
    public struct Line: Sendable, Identifiable, Equatable {
        public let id: Int
        public let at: Date
        public let nick: String
        public let flairs: [String]
        public let text: String
    }

    public static let pageSize = 50

    nonisolated(unsafe) private static var restingUntil = Date.distantPast

    /// A page of mentions of `nick`, newest first. Nil when polecat.me can't
    /// be asked right now or didn't answer.
    public static func page(_ nick: String, offset: Int = 0) async -> [Line]? {
        guard Date() >= restingUntil else { return nil }
        let name = nick.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? nick
        var parts = URLComponents(string: "https://polecat.me/api/mentions/\(name)")!
        parts.queryItems = [URLQueryItem(name: "size", value: "\(pageSize)"),
                            URLQueryItem(name: "offset", value: "\(offset)")]
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(Gleep.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        let remaining = http.value(forHTTPHeaderField: "RateLimit-Remaining").flatMap(Int.init)
        if http.statusCode == 429 || remaining == 0 {
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                ?? http.value(forHTTPHeaderField: "RateLimit-Reset").flatMap(Double.init) ?? 60
            restingUntil = Date().addingTimeInterval(min(max(wait, 1), 3600))
        }
        guard (200..<300).contains(http.statusCode) else { return nil }
        return parse(data)?.sorted { $0.at > $1.at }
    }

    /// `[{id, date (ms), nick, flairs ("a,b"), text}]`.
    static func parse(_ data: Data) -> [Line]? {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return rows.compactMap { o in
            guard let ms = (o["date"] as? NSNumber)?.doubleValue, let nick = o["nick"] as? String else { return nil }
            return Line(id: (o["id"] as? NSNumber)?.intValue ?? Int(ms),
                        at: Date(timeIntervalSince1970: ms / 1000),
                        nick: nick,
                        flairs: (o["flairs"] as? String ?? "").split(separator: ",").map(String.init),
                        text: o["text"] as? String ?? "")
        }
    }
}

import Foundation

/// What the site's own user menu shows about someone, from
/// `/api/chat/userinfo`: anonymous, by name, so it works signed out too.
/// Glorp's user sheet reads the same thing.
public struct UserInfo: Sendable, Equatable {
    public let nick: String
    public let features: [String]
    public let joined: Date?
    public let age: String?
    public let gender: String?
    public let bio: String?
    /// What they have open on the Big Screen right now, by the site's word.
    public let watching: EmbedRef?

    public enum Lookup: Sendable, Equatable {
        case found(UserInfo)
        case notFound
        case failed
    }

    public static func look(up nick: String) async -> Lookup {
        var parts = URLComponents(string: "https://www.destiny.gg/api/chat/userinfo")!
        parts.queryItems = [URLQueryItem(name: "username", value: nick)]
        guard let url = parts.url else { return .failed }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Gleep.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return .failed }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return .notFound }
        return parse(data).map(Lookup.found) ?? .failed
    }

    static func parse(_ data: Data) -> UserInfo? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["success"] as? Bool == true,
              let d = body["data"] as? [String: Any],
              let nick = d["nick"] as? String else { return nil }
        func text(_ key: String) -> String? {
            (d[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        var watching: EmbedRef?
        if let w = d["watching"] as? [String: Any],
           let platform = w["platform"] as? String, let id = w["id"] as? String {
            watching = EmbedRef.scan("#\(platform)/\(id)").first
        }
        return UserInfo(nick: nick,
                        features: d["features"] as? [String] ?? [],
                        joined: text("createdDate").flatMap { ISO8601DateFormatter().date(from: $0) },
                        age: text("age").map(label),
                        gender: text("gender").map(label),
                        bio: text("bio"),
                        watching: watching)
    }

    /// The site's words for its age and gender values.
    private static func label(_ value: String) -> String {
        switch value {
        case "under-18": "Under 18"
        case "male": "Male"
        case "female": "Female"
        case "nonbinary": "Nonbinary"
        default: value
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

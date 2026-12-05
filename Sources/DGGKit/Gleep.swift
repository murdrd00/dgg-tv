import Foundation

/// What the app calls itself to the services it uses. StrawWaffle, whose
/// Glorp shares destiny.gg's APIs and runs the sync server, asked for "Gleep"
/// in the User-Agent so he can tell this app's traffic apart.
public enum Gleep {
    public static let userAgent = "Gleep/0.1 (tvOS)"

    /// A request that says it's from this app.
    public static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return r
    }
}

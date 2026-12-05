import Foundation
import Observation
import Security
import CryptoKit
import DGGKit

/// Glorp's settings sync (StrawWaffle's Glorp app and userscript), with his
/// permission. Connecting signs in on destiny.gg on a phone, through a QR
/// code, while the TV asks every 2 seconds whether that finished. Then the
/// settings come and go as plain JSON from Glorp's server, which can read them.
///
/// Only some of Glorp's settings mean anything on a TV, and the TV only shows
/// them: name icons, hidden phrases and hidden flair icons arrive from the
/// other apps. The one setting that goes both ways is what happens to other
/// streams' chat. Everything else is passed back untouched.
///
/// As in Glorp, each setting carries when it last changed and the newer one
/// wins; what changed here is found by comparing with what the last sync left.
@MainActor @Observable
final class GlorpSync {
    static let server = "https://glorp-api.strawwaffle.dev"

    /// The destiny.gg nick this TV syncs as, or nil.
    private(set) var nick: String? = UserDefaults.standard.string(forKey: Key.nick)
    /// The last sync's outcome, for Settings.
    private(set) var status: String?
    /// A sync is under way, for Settings' spinner.
    private(set) var syncing = false
    /// The sign-in page, while waiting for it to finish on the phone.
    private(set) var signInURL: URL?

    /// Emoji shown before people's names, by lowercased nick.
    private(set) var nameIcons: [String: String] = [:]
    private(set) var hiddenFlairs: Set<String> = []
    private(set) var hiddenPhrases: [String] = [] { didSet { traps = hiddenPhrases.compactMap(Trap.init) } }
    @ObservationIgnored private var traps: [Trap] = []

    /// What Glorp does with chat from people watching a stream, by
    /// "platform/id" in lower case. Only one stream can be "only".
    private(set) var streamRules: [String: StreamRule] = [:]
    /// This app's look profile's colours, as "#rrggbb": the background of
    /// lines that mention you, and greentext's colour.
    private(set) var mentionColor: String?
    private(set) var greentextColor: String?
    /// Goes up when those change, so drawn lines are drawn again.
    private(set) var looks = 0

    enum StreamRule: Equatable { case hide, only, highlight(String) }

    /// The look profile this app reads (Glorp's are `browser` and `mobile`).
    static let profile = "tv"

    /// The TV's "Darken other embeds' chat", which Glorp calls other streams.
    @ObservationIgnored var darkens: () -> Bool = { true }
    @ObservationIgnored var setDarkens: (Bool) -> Void = { _ in }
    /// The TV's chat theme, which goes both ways as its look profile's theme.
    @ObservationIgnored var theme: () -> String = { "" }
    @ObservationIgnored var setTheme: (String) -> Void = { _ in }

    private static let themeKey = "look.\(profile).theme"

    @ObservationIgnored private var claimTask: Task<Void, Never>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lastRun = Date.distantPast

    private enum Key {
        static let nick = "glorp.nick", snapshot = "glorp.snapshot"
        static let icons = "glorp.icons", flairs = "glorp.flairs", phrases = "glorp.phrases"
        static let shown = "glorp.shown"
    }
    private static let every: TimeInterval = 5 * 60, retry: TimeInterval = 60

    init() {
        let d = UserDefaults.standard
        nameIcons = d.dictionary(forKey: Key.icons) as? [String: String] ?? [:]
        hiddenFlairs = Set(d.stringArray(forKey: Key.flairs) ?? [])
        hiddenPhrases = d.stringArray(forKey: Key.phrases) ?? []
        traps = hiddenPhrases.compactMap(Trap.init)
        if let data = d.data(forKey: Key.shown),
           case .object(let o)? = try? JSONDecoder().decode(JSON.self, from: data) { show(o) }
    }

    var connected: Bool { nick != nil }

    /// Whether a message is hidden by a phrase or a stream's rule from Glorp.
    /// Your own always show, and a rule never hides one that mentions you.
    func hides(_ line: ChatLine, me: String?, mentionsMe: Bool) -> Bool {
        guard line.nick.lowercased() != me?.lowercased() else { return false }
        if traps.contains(where: { $0.catches(line.text) }) { return true }
        guard !streamRules.isEmpty, !mentionsMe, let on = Self.stream(line.watching) else { return false }
        if streamRules[on] == .hide { return true }
        return streamRules.contains { $0.value == .only && $0.key != on }
    }

    /// The colour Glorp highlights this person's stream in, if it does.
    func highlight(_ watching: Watching?) -> String? {
        guard !streamRules.isEmpty, let on = Self.stream(watching),
              case .highlight(let hex)? = streamRules[on] else { return nil }
        return hex
    }

    private static func stream(_ w: Watching?) -> String? {
        w.map { "\($0.platform)/\($0.id)".lowercased() }
    }

    // MARK: - Running

    /// Syncs now if connected, then every few minutes, and soon after the
    /// shared setting changes here.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.due { await self.sync() }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private var due: Bool {
        guard connected else { return false }
        let here = current(), was = snapshot()
        return Date().timeIntervalSince(lastRun) > Self.every
            || here["otherStreams"] != was["otherStreams"]?.value
            || here[Self.themeKey].map { $0 != was[Self.themeKey]?.value } ?? false
    }

    // MARK: - Connecting

    func connect() {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return }
        let secret = bytes.map { String(format: "%02x", $0) }.joined()
        signInURL = URL(string: "\(Self.server)/sync/login?claim=\(Self.sha256(secret))")
        status = nil
        claimTask?.cancel()
        claimTask = Task { [weak self] in
            let until = Date().addingTimeInterval(10 * 60)
            var started = false
            while !Task.isCancelled, Date() < until {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                switch await self.claim(secret) {
                case .done: return
                case .pending: started = true
                case .gone where started:
                    self.stopConnecting("The sign-in didn't finish. Try again.")
                    return
                case .gone, nil: break
                }
            }
            self?.stopConnecting("The sign-in took too long. Try again.")
        }
    }

    func cancelConnect() { stopConnecting(nil) }

    private func stopConnecting(_ why: String?) {
        claimTask?.cancel()
        claimTask = nil
        signInURL = nil
        if let why { status = why }
    }

    private enum Claim { case done, pending, gone }

    private func claim(_ secret: String) async -> Claim? {
        var req = request("/sync/claim", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["claim": secret])
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let code = (response as? HTTPURLResponse)?.statusCode else { return nil }
        switch code {
        case 200:
            guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = body["token"] as? String else { return nil }
            Token.save(token)
            let name = body["nick"] as? String ?? ""
            UserDefaults.standard.set(name, forKey: Key.nick)
            // What's on the server wins over this TV's settings, never synced.
            UserDefaults.standard.removeObject(forKey: Key.snapshot)
            nick = name
            signInURL = nil
            claimTask = nil
            lastRun = .distantPast
            await sync()
            return .done
        case 202: return .pending
        case 404: return .gone
        default: return nil
        }
    }

    func disconnect() async {
        if let token = Token.load() {
            var req = request("/sync/logout", method: "POST")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? await URLSession.shared.data(for: req)
        }
        forget(nil)
    }

    /// Keeps what came from Glorp: it was this TV's to show, and still is.
    private func forget(_ why: String?) {
        Token.save(nil)
        UserDefaults.standard.removeObject(forKey: Key.nick)
        UserDefaults.standard.removeObject(forKey: Key.snapshot)
        nick = nil
        status = why
    }

    // MARK: - Syncing

    typealias Stamped = [String: (value: JSON, time: Int64)]

    /// This TV's own value for each setting it has. Glorp's Hide reads as
    /// darkened here, so it stays Hide unless the switch is turned off.
    private func current() -> [String: JSON] {
        let was = snapshot()["otherStreams"]?.value
        let other: JSON = darkens() ? (was == .string("Hide") ? .string("Hide") : .string("Dim")) : .string("Show")
        var mine: [String: JSON] = [

            "otherStreams": other,
            "nameIcons": .object(nameIcons.mapValues(JSON.string)),
            "hiddenPhrases": .array(hiddenPhrases.map(JSON.string)),
            "hiddenFlairs": .array(hiddenFlairs.sorted().map(JSON.string)),
        ]
        // Only once the TV's profile is in Glorp's list, so a deleted one's
        // theme stays null.
        if hasProfile() { mine[Self.themeKey] = .string(theme()) }
        return mine
    }

    private func hasProfile() -> Bool {
        guard case .array(let list)? = snapshot()["profiles"]?.value else { return false }
        return list.contains {
            if case .object(let o) = $0 { o["id"] == .string(Self.profile) } else { false }
        }
    }

    private func take(_ key: String, _ value: JSON) {
        let d = UserDefaults.standard
        switch (key, value) {
        case ("otherStreams", .string(let s)):
            setDarkens(s != "Show")
        case (Self.themeKey, .string(let s)):
            setTheme(s)
        case ("nameIcons", .object(let o)):
            nameIcons = Dictionary(o.compactMap { k, v in
                guard case .string(let icon) = v, !icon.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                return (k.lowercased(), String(icon.prefix(8)))
            }, uniquingKeysWith: { a, _ in a })
            d.set(nameIcons, forKey: Key.icons)
        case ("hiddenPhrases", .array(let a)):
            hiddenPhrases = a.compactMap { if case .string(let s) = $0 { s } else { nil } }
            d.set(hiddenPhrases, forKey: Key.phrases)
        case ("hiddenFlairs", .array(let a)):
            hiddenFlairs = Set(a.compactMap { if case .string(let s) = $0 { s } else { nil } })
            d.set(hiddenFlairs.sorted(), forKey: Key.flairs)
        default: break
        }
    }

    private func snapshot() -> Stamped {
        guard let data = UserDefaults.standard.data(forKey: Key.snapshot),
              case .object(let o)? = try? JSONDecoder().decode(JSON.self, from: data) else { return [:] }
        return Self.decode(o)
    }

    private static func decode(_ o: [String: JSON]) -> Stamped {
        var out: Stamped = [:]
        for (k, e) in o {
            guard case .object(let vt) = e, let v = vt["v"] else { continue }
            var t: Int64 = 0
            if case .number(let n)? = vt["t"] { t = Int64(n) }
            out[k] = (v, t)
        }
        return out
    }

    private static func encode(_ s: Stamped) -> JSON {
        .object(s.mapValues { .object(["v": $0.value, "t": .number(Double($0.time))]) })
    }

    private static func same(_ a: Stamped, _ b: Stamped) -> Bool {
        a.count == b.count && a.allSatisfy { k, vt in b[k].map { $0.value == vt.value && $0.time == vt.time } ?? false }
    }

    /// The newer of each setting; ones this TV doesn't have are kept as they came.
    private static func merge(_ mine: Stamped, _ theirs: Stamped) -> Stamped {
        var merged = theirs
        for (k, vt) in mine where theirs[k].map({ vt.time > $0.time }) ?? true { merged[k] = vt }
        return merged
    }

    private func keep(_ merged: Stamped) {
        let here = current()
        for (k, vt) in merged where here[k] != nil && here[k] != vt.value { take(k, vt.value) }
        UserDefaults.standard.set(try? JSONEncoder().encode(Self.encode(merged)), forKey: Key.snapshot)
        let look = "look.\(Self.profile)."
        let shown = merged.filter { $0.key == "streamRules" || $0.key.hasPrefix(look) }.mapValues(\.value)
        show(shown)
        UserDefaults.standard.set(try? JSONEncoder().encode(JSON.object(shown)), forKey: Key.shown)
    }

    /// Takes the settings this app only shows, keeping only values it can read.
    private func show(_ o: [String: JSON]) {
        var rules: [String: StreamRule] = [:]
        if case .object(let r)? = o["streamRules"] {
            for (k, v) in r {
                guard case .string(let rule) = v, k.wholeMatch(of: /[a-zA-Z]+\/[\w.:-]{1,80}/) != nil else { continue }
                let lower = rule.lowercased()
                if lower == "hide" { rules[k.lowercased()] = .hide }
                else if lower == "only", !rules.values.contains(.only) { rules[k.lowercased()] = .only }
                else if lower.hasPrefix("highlight:"), let hex = Self.hex(String(lower.dropFirst(10))) {
                    rules[k.lowercased()] = .highlight(hex)
                }
            }
        }
        if rules != streamRules { streamRules = rules }
        func colour(_ name: String) -> String? {
            if case .string(let s)? = o["look.\(Self.profile).\(name)"] { return Self.hex(s) }
            return nil
        }
        let mention = colour("mentionColor"), green = colour("greentextColor")
        guard mention != mentionColor || green != greentextColor else { return }
        mentionColor = mention
        greentextColor = green
        looks += 1
    }

    private static func hex(_ s: String) -> String? {
        s.wholeMatch(of: /#[0-9a-fA-F]{6}/) != nil ? s.lowercased() : nil
    }

    func sync() async {
        guard !syncing else { return }
        syncing = true
        let started = Date()
        await run()
        // Long enough to see, or a quick one would only flicker.
        let left = 0.6 - Date().timeIntervalSince(started)
        if left > 0 { try? await Task.sleep(for: .seconds(left)) }
        syncing = false
    }

    private func run() async {
        guard let token = Token.load() else { return }
        let at = Date()
        lastRun = at
        do {
            let before = snapshot()
            let stamp = Int64(at.timeIntervalSince1970 * 1000)
            var mine: Stamped = [:]
            for (k, v) in current() {
                if let was = before[k], was.value == v { mine[k] = was } else { mine[k] = (v, before.isEmpty ? 0 : stamp) }
            }
            var get = request("/sync")
            get.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: get)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { return forget("This TV was disconnected from Glorp. Connect again to sync.") }
            guard code == 200 else { throw SyncError("the server answered \(code)") }
            var theirs = try Self.stored(data)
            var merged = Self.withProfile(Self.merge(mine, theirs.settings), stamp)
            keep(merged)
            for attempt in 0..<2 where !Self.same(merged, theirs.settings) {
                var put = request("/sync", method: "PUT")
                put.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                put.setValue("application/json", forHTTPHeaderField: "Content-Type")
                put.httpBody = try JSONEncoder().encode(JSON.object(["data": Self.encode(merged), "version": .number(Double(theirs.version))]))
                let (sent, answer) = try await URLSession.shared.data(for: put)
                let status = (answer as? HTTPURLResponse)?.statusCode ?? 0
                if status == 409, attempt == 0 {
                    theirs = try Self.stored(sent)
                    merged = Self.merge(merged, theirs.settings)
                    // The list as it is now, with this app's profile added again.
                    merged["profiles"] = theirs.settings["profiles"]
                    merged = Self.withProfile(merged, stamp)
                    keep(merged)
                    continue
                }
                if status == 401 { return forget("This TV was disconnected from Glorp. Connect again to sync.") }
                guard (200..<300).contains(status) else { throw SyncError("the server answered \(status)") }
                break
            }
            // Which way things went: settings take whichever side changed
            // them last.
            let got = mine.keys.filter { merged[$0]?.value != mine[$0]?.value }.count
            let sent = merged.keys.filter { merged[$0]?.value != theirs.settings[$0]?.value }.count
            status = "Synced at \(at.formatted(date: .omitted, time: .shortened)). " + Self.moved(got: got, sent: sent)
        } catch {
            lastRun = at.addingTimeInterval(-Self.every + Self.retry)
            status = "Couldn't sync: \((error as? SyncError)?.text ?? "no connection")"
        }
    }

    /// Adds this app's own look profile to Glorp's list, as StrawWaffle
    /// suggested, so the TV can have a look of its own. Only once the list
    /// exists (Glorp makes its two defaults first), and never again once
    /// someone has deleted it, which leaves its values null.
    private static func withProfile(_ s: Stamped, _ stamp: Int64) -> Stamped {
        guard case .array(let list)? = s["profiles"]?.value, list.count < 10 else { return s }
        let ids = list.compactMap { p -> String? in
            if case .object(let o) = p, case .string(let id)? = o["id"] { return id }
            return nil
        }
        let deleted = s.contains { $0.key.hasPrefix("look.\(profile).") && $0.value.value == .null }
        guard !ids.contains(profile), !deleted else { return s }
        var out = s
        out["profiles"] = (.array(list + [.object(["id": .string(profile), "name": .string("TV")])]), stamp)
        return out
    }

    static func moved(got: Int, sent: Int) -> String {
        func settings(_ n: Int) -> String { n == 1 ? "1 setting" : "\(n) settings" }
        switch (got, sent) {
        case (0, 0): return "Everything was already the same."
        case (_, 0): return "\(settings(got)) came from Glorp."
        case (0, _): return "\(settings(sent)) went to Glorp."
        default: return "\(settings(got)) came from Glorp and \(sent) went to it."
        }
    }

    private static func stored(_ data: Data) throws -> (settings: Stamped, version: Int64) {
        guard case .object(let body) = try JSONDecoder().decode(JSON.self, from: data) else { throw SyncError("an odd answer") }
        var version: Int64 = 0
        if case .number(let n)? = body["version"] { version = Int64(n) }
        if case .object(let d)? = body["data"] { return (decode(d), version) }
        return ([:], version)
    }

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        var r = Gleep.request(URL(string: Self.server + path)!)
        r.httpMethod = method
        r.timeoutInterval = 10
        return r
    }

    private struct SyncError: Error { let text: String; init(_ t: String) { text = t } }

    private static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A hidden phrase as Glorp matches it: anywhere in the message, ignoring
/// case, or a pattern written `/like this/`.
private struct Trap {
    let text: String
    let pattern: NSRegularExpression?

    init?(_ raw: String) {
        let typed = raw.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return nil }
        text = typed.lowercased()
        if typed.count > 2, typed.hasPrefix("/"), typed.hasSuffix("/") {
            pattern = try? NSRegularExpression(pattern: String(typed.dropFirst().dropLast()), options: .caseInsensitive)
        } else { pattern = nil }
    }

    func catches(_ message: String) -> Bool {
        if let pattern {
            return pattern.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) != nil
        }
        return message.lowercased().contains(text)
    }
}

/// Plain JSON, for passing on settings this TV doesn't know as they came.
enum JSON: Codable, Equatable {
    case string(String), number(Double), bool(Bool), null
    case array([JSON]), object([String: JSON])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n):
            if n == n.rounded(), abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

/// The sync token, in the Keychain.
private enum Token {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.murdrd.dggtv.glorpsync",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String?) {
        SecItemDelete(query as CFDictionary)
        guard let token, let data = token.data(using: .utf8) else { return }
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

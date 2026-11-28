import Foundation
import Network
import DGGKit

/// Fetches a stream's chunks several at a time and hands them to AVPlayer from
/// memory, through a tiny web server on the TV itself (127.0.0.1).
///
/// AVPlayer downloads one chunk at a time on one connection. To some servers,
/// over some links (AngelThump over Starlink was measured at 5-12 Mbps a
/// connection for an 8 Mbps stream, against about 40 with four at once), that
/// one connection is barely faster than the stream, so every hiccup is a stall
/// it can't catch up from. Apple doesn't let an app hand chunks to AVPlayer any
/// other way: a resource loader may serve playlists, not media.
///
/// Playlists pass through with their chunk addresses pointed here, and every
/// chunk a playlist lists starts downloading at once, in parallel.
final class ChunkRelay: @unchecked Sendable {
    static let shared = ChunkRelay()

    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16?
    private var waiting: [CheckedContinuation<UInt16?, Never>] = []
    private let store = ChunkStore()
    private let queue = DispatchQueue(label: "com.murdrd.dggtv.chunkrelay")

    /// The address to give AVPlayer for `url`, or nil to play it directly.
    func url(for url: URL) async -> URL? {
        guard let port = await readyPort() else { return nil }
        return Self.local(port: port, kind: "p", for: url)
    }

    private static func local(port: UInt16, kind: String, for url: URL) -> URL? {
        let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return URL(string: "http://127.0.0.1:\(port)/\(kind)?u=\(encoded)")
    }

    private func readyPort() async -> UInt16? {
        await withCheckedContinuation { (done: CheckedContinuation<UInt16?, Never>) in
            lock.lock()
            if let port { lock.unlock(); done.resume(returning: port); return }
            waiting.append(done)
            let starting = listener != nil
            lock.unlock()
            if !starting { start() }
        }
    }

    /// A fresh server on a new port. After the TV slept with the app in the
    /// background, the old one stopped answering without saying so, and an
    /// AV1 stream (which has no plain fallback) loaded forever. Called when the
    /// app comes back, and when a stream couldn't reach it.
    func restart() {
        lock.lock()
        let old = listener
        listener = nil
        port = nil
        let someoneWaiting = !waiting.isEmpty
        lock.unlock()
        old?.cancel()
        if someoneWaiting { start() }
    }

    private func finishWaiting(_ port: UInt16?) {
        lock.lock()
        let all = waiting
        waiting = []
        self.port = port
        if port == nil { listener = nil }
        lock.unlock()
        all.forEach { $0.resume(returning: port) }
    }

    private func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: params) else { finishWaiting(nil); return }
        lock.lock(); self.listener = listener; lock.unlock()
        let me = ObjectIdentifier(listener)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            // One replaced by `restart` mustn't clear its successor.
            let current = self.lock.withLock { self.listener.map(ObjectIdentifier.init) == me }
            switch state {
            case .ready where current:
                self.finishWaiting(listener?.port?.rawValue)
            case .failed, .cancelled:
                // Next use starts a new one, e.g. after the TV slept.
                listener?.cancel()
                if current { self.finishWaiting(nil) }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        listener.start(queue: queue)
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                  let line = request.split(separator: "\r\n").first else {
                connection.cancel(); return
            }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let comps = URLComponents(string: String(parts[1])),
                  let target = comps.queryItems?.first(where: { $0.name == "u" })?.value.flatMap(URL.init(string:)) else {
                self.respond(connection, status: "400 Bad Request", type: "text/plain", body: Data()); return
            }
            let port = self.lock.withLock { self.port } ?? 0
            Task {
                if comps.path == "/p" {
                    guard let (body, _) = await self.store.fetchPlaylist(target),
                          let text = String(data: body, encoding: .utf8) else {
                        self.respond(connection, status: "502 Bad Gateway", type: "text/plain", body: Data()); return
                    }
                    let (rewritten, chunks) = Self.rewrite(text, base: target, port: port)
                    await self.store.prefetch(chunks)
                    self.respond(connection, status: "200 OK", type: "application/vnd.apple.mpegurl",
                                 body: Data(rewritten.utf8))
                } else if let (body, type) = await self.store.chunk(target) {
                    self.respond(connection, status: "200 OK", type: type, body: body)
                } else {
                    self.respond(connection, status: "502 Bad Gateway", type: "text/plain", body: Data())
                }
            }
        }
    }

    private func respond(_ connection: NWConnection, status: String, type: String, body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Points every address in a playlist here: playlists to /p, chunks (and
    /// the init chunk) to /c. Returns the chunks, oldest first.
    static func rewrite(_ text: String, base: URL, port: UInt16) -> (String, [URL]) {
        var chunks: [URL] = []
        func swap(_ address: String) -> String {
            guard let absolute = URL(string: address, relativeTo: base)?.absoluteURL else { return address }
            let isPlaylist = absolute.path.lowercased().hasSuffix(".m3u8")
            if !isPlaylist { chunks.append(absolute) }
            return local(port: port, kind: isPlaylist ? "p" : "c", for: absolute)?.absoluteString ?? address
        }
        let lines = text.components(separatedBy: "\n").map { raw -> String in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { return raw }
            if !line.hasPrefix("#") { return swap(line) }
            guard let a = line.range(of: "URI=\""),
                  let b = line[a.upperBound...].firstIndex(of: "\"") else { return raw }
            return line.replacingCharacters(in: a.upperBound..<b, with: swap(String(line[a.upperBound..<b])))
        }
        return (lines.joined(separator: "\n"), chunks)
    }
}

/// Chunk downloads, shared between the prefetch and AVPlayer asking for them.
private actor ChunkStore {
    private var tasks: [URL: Task<(Data, String)?, Never>] = [:]
    private var order: [URL] = []
    /// Separate sessions, because each keeps its own connections. In one
    /// session HTTP/2 puts every download on a single connection, which is the
    /// slow pipe this is here to get around.
    private let sessions: [URLSession] = (0..<8).map { _ in
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }
    private var turn = 0
    private func nextSession() -> URLSession {
        turn = (turn + 1) % sessions.count
        return sessions[turn]
    }

    /// AngelThump servers that stopped answering, and the one used instead.
    private var swapped: [String: String] = [:]

    private func routed(_ url: URL) -> URL {
        guard AngelThumpEdges.isEdge(url), let host = url.host?.lowercased(),
              let other = swapped[host] else { return url }
        return AngelThumpEdges.on(other, url)
    }

    func fetchPlaylist(_ url: URL) async -> (Data, String)? {
        let target = routed(url)
        guard AngelThumpEdges.isEdge(url) else { return await Self.get(target, nextSession()) }
        // A server that goes quiet mid-stream is swapped for one that answers,
        // well before the player runs out of picture.
        if let text = await AngelThumpEdges.fetch(target, timeout: 4) {
            return (Data(text.utf8), "application/vnd.apple.mpegurl")
        }
        guard let host = url.host?.lowercased(),
              let (other, text) = await AngelThumpEdges.fastest(
                for: url, excluding: [target.host?.lowercased() ?? ""]) else { return nil }
        swapped[host] = other.host?.lowercased()
        return (Data(text.utf8), "application/vnd.apple.mpegurl")
    }

    func prefetch(_ urls: [URL]) {
        for url in urls where tasks[url] == nil { begin(url) }
    }

    func chunk(_ url: URL) async -> (Data, String)? {
        let task = tasks[url] ?? begin(url)
        let result = await task.value
        // A failed download gets another go next time it's asked for.
        if result == nil { tasks[url] = nil }
        return result
    }

    @discardableResult
    private func begin(_ url: URL) -> Task<(Data, String)?, Never> {
        let parts = (0..<Self.pieces).map { _ in nextSession() }
        let from = routed(url)
        let task = Task { await Self.getInPieces(from, parts) }
        tasks[url] = task
        order.append(url)
        // About a minute of 2-second chunks, so memory stays small.
        while order.count > 30 { tasks[order.removeFirst()] = nil }
        return task
    }

    /// One chunk still takes a connection 1-3s, so it comes as this many byte
    /// ranges, each on its own connection. The last range is open-ended, so a
    /// chunk of any size arrives whole; ranges past its end come back empty.
    private static let pieces = 4
    private static let pieceSize = 600_000

    private static func getInPieces(_ url: URL, _ sessions: [URLSession]) async -> (Data, String)? {
        for _ in 0..<2 {
            let results = await withTaskGroup(of: (Int, Data?, Int, String?).self) { group in
                for (i, session) in sessions.enumerated() {
                    group.addTask {
                        var request = URLRequest(url: url)
                        let from = i * pieceSize
                        let to = i == sessions.count - 1 ? "" : String(from + pieceSize - 1)
                        request.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
                        guard let (data, response) = try? await session.data(for: request),
                              let http = response as? HTTPURLResponse else { return (i, nil, 0, nil) }
                        return (i, data, http.statusCode, http.value(forHTTPHeaderField: "Content-Type"))
                    }
                }
                var all: [(Int, Data?, Int, String?)] = []
                for await r in group { all.append(r) }
                return all.sorted { $0.0 < $1.0 }
            }
            // A server that ignores ranges sends the whole chunk every time.
            if let whole = results.first(where: { $0.2 == 200 }), let data = whole.1 {
                return (data, whole.3 ?? "application/octet-stream")
            }
            var body = Data()
            var complete = true
            var ended = false
            for (_, data, status, _) in results {
                if status == 206, let data, !ended {
                    body.append(data)
                    if data.count < pieceSize { ended = true }
                } else if status == 416 {
                    ended = true
                } else if status != 206 {
                    complete = false
                }
            }
            if complete, !body.isEmpty {
                return (body, results.first?.3 ?? "application/octet-stream")
            }
        }
        return nil
    }

    private static func get(_ url: URL, _ session: URLSession) async -> (Data, String)? {
        for _ in 0..<2 {
            if let (data, response) = try? await session.data(from: url),
               let http = response as? HTTPURLResponse, http.statusCode == 200 {
                return (data, http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
            }
        }
        return nil
    }
}

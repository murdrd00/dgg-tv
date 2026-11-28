import AVFoundation
import OSLog

/// Plays an AngelThump stream sent as AV1 on an Apple TV with no AV1 hardware.
///
/// AVPlayer can't: Apple only decodes AV1 in hardware. So this does what
/// AVPlayer would, by hand. It reads the HLS playlist, downloads the chunks,
/// unpacks them (`FMP4`), decodes the video in software (`AV1Decoder`), and
/// hands the pictures and the untouched AAC sound to Apple's renderers, which
/// a synchronizer keeps on one clock.
///
/// It only keeps a fraction of a second of decoded pictures in hand, since
/// each 1080p picture is 3 MB; the downloaded chunks are the real buffer.
final class AV1Player: @unchecked Sendable {
    private static let log = Logger(subsystem: "DGGTV", category: "av1")

    let displayLayer = AVSampleBufferDisplayLayer()
    private let audio = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()
    private var video: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }

    /// Main thread: a picture is up and moving.
    private(set) var hasPicture = false
    /// Main thread: it gave up; `onFailure` has run.
    private(set) var failed = false
    var isPlaying: Bool { hasPicture && !failed }

    private var loader: Task<Void, Never>?
    private var onFailure: (@MainActor () -> Void)?
    private var soundObservers: [NSKeyValueObservation] = []

    private let lock = NSLock()
    private var _generation = 0
    private var generation: Int { lock.withLock { _generation } }
    /// Changes with each stream, so a watcher can tell a new one started.
    var stream: Int { generation }

    /// One picture for the black-bar check, kept only when asked for so no
    /// extra pictures are held: `takeFrame` hands over the last one and asks
    /// for the next.
    private var wantsFrame = true
    private var latestFrame: CVPixelBuffer?
    func takeFrame() -> CVPixelBuffer? {
        lock.withLock {
            defer { latestFrame = nil; wantsFrame = true }
            return latestFrame
        }
    }

    /// How far ahead to decode, and how much downloaded video a stall waits for.
    /// 0.4s is 24 pictures at 60 fps, enough to ride out a slow frame on the
    /// TV's efficiency cores, at about 3 MB a picture.
    private static let decodeAhead = 0.4
    private static let refill = 1.5

    // Everything below belongs to `work`.
    private let work = DispatchQueue(label: "com.murdrd.dggtv.av1", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var decoder: AV1Decoder?
    private var videoTrack: FMP4.Track?
    private var audioFormat: CMAudioFormatDescription?
    private var videoFormat: CMVideoFormatDescription?
    private var samples: [FMP4.Sample] = []
    private var nextSample = 0
    private var sentConfig = false
    private var audioBuffers: [CMSampleBuffer] = []
    private var decoded: [CMSampleBuffer] = []
    private var audioStarted = false
    private var firstTime: CMTime?
    private var videoEnd = CMTime.invalid
    private var started = false
    private var stalled = false
    private var badFrames = 0
    private var stats = Stats()

    private struct Stats {
        var since = Date()
        var cpu = AV1Player.cpuSeconds()
        var frames = 0
        var late = 0
        var stalls = 0
        var decodeTime: TimeInterval = 0
    }

    init() {
        displayLayer.videoGravity = .resizeAspect
        sync.addRenderer(video)
        sync.addRenderer(audio)
    }

    /// Follows that player's mute switch and volume, so the app's sound
    /// handling, which works on the AVPlayer in the same slot, works here too.
    func mirror(_ player: AVPlayer) {
        soundObservers = [
            player.observe(\.isMuted, options: [.initial, .new]) { [audio] p, _ in audio.isMuted = p.isMuted },
            player.observe(\.volume, options: [.initial, .new]) { [audio] p, _ in audio.volume = p.volume },
        ]
    }

    // MARK: - Control (main thread)

    @MainActor
    func play(master: URL, onFailure: @escaping @MainActor () -> Void) {
        stop()
        self.onFailure = onFailure
        let gen = generation
        work.async { [self] in
            do { decoder = try AV1Decoder() } catch {
                report("decoder wouldn't open", gen)
                return
            }
            stats = Stats()
            let t = DispatchSource.makeTimerSource(queue: work)
            t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.pump() }
            t.resume()
            timer = t
        }
        loader = Task.detached(priority: .userInitiated) { [weak self] in
            // Through the relay, which fetches each chunk as several pieces on
            // separate connections. On one connection AngelThump can be barely
            // faster than the stream, and the download ran dry on the TV.
            let source = await ChunkRelay.shared.url(for: master) ?? master
            // A relay that's stopped answering gets replaced, and this stream
            // goes direct rather than waiting on it.
            if source != master, await Self.get(source) == nil {
                Self.log.error("relay didn't answer; restarting it and going direct")
                ChunkRelay.shared.restart()
                await self?.download(master: master, gen: gen)
            } else {
                await self?.download(master: source, gen: gen)
            }
        }
    }

    @MainActor
    func stop() {
        loader?.cancel()
        loader = nil
        lock.withLock { _generation += 1 }
        hasPicture = false
        failed = false
        work.async { [self] in
            timer?.cancel()
            timer = nil
            sync.rate = 0
            video.flush(removingDisplayedImage: true, completionHandler: nil)
            audio.flush()
            decoder = nil
            videoTrack = nil
            audioFormat = nil
            videoFormat = nil
            samples = []
            nextSample = 0
            sentConfig = false
            audioBuffers = []
            decoded = []
            audioStarted = false
            firstTime = nil
            videoEnd = .invalid
            started = false
            stalled = false
            badFrames = 0
        }
    }

    private func report(_ why: String, _ gen: Int) {
        Self.log.error("giving up: \(why, privacy: .public)")
        DispatchQueue.main.async { [self] in
            guard gen == generation, !failed else { return }
            failed = true
            MainActor.assumeIsolated { onFailure?() }
        }
    }

    // MARK: - Downloading

    private struct Playlist {
        var target: Double = 2
        var mediaSequence = 0
        var map: URL?
        var segments: [(seq: Int, url: URL)] = []
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 10
        // A live playlist changes every couple of seconds; a cached copy
        // would starve the player.
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c)
    }()

    private static func get(_ url: URL) async -> Data? {
        guard let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    private static func parsePlaylist(_ text: String, base: URL) -> Playlist {
        var p = Playlist()
        var seq: Int?
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                p.target = Double(line.dropFirst(22)) ?? 2
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                p.mediaSequence = Int(line.dropFirst(22)) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:"), let a = line.range(of: "URI=\""),
                      let b = line[a.upperBound...].firstIndex(of: "\"") {
                p.map = URL(string: String(line[a.upperBound..<b]), relativeTo: base)?.absoluteURL
            } else if !line.isEmpty, !line.hasPrefix("#"),
                      let u = URL(string: line, relativeTo: base)?.absoluteURL {
                let s = seq ?? p.mediaSequence
                p.segments.append((s, u))
                seq = s + 1
            }
        }
        return p
    }

    private func download(master: URL, gen: Int) async {
        guard let masterData = await Self.get(master),
              let masterText = String(data: masterData, encoding: .utf8),
              let line = masterText.components(separatedBy: "\n")
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              let media = URL(string: line, relativeTo: master)?.absoluteURL else {
            report("no playlist", gen)
            return
        }
        var setup: FMP4.Init?
        var next: Int?
        var misses = 0
        var fetchQueue: AsyncStream<Task<Data?, Never>>.Continuation?
        defer { fetchQueue?.finish() }
        while !Task.isCancelled, gen == generation {
            guard let data = await Self.get(media), let text = String(data: data, encoding: .utf8) else {
                misses += 1
                // About 15s of nothing: the stream has gone.
                if misses > 15 { report("playlist gone", gen); return }
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            misses = 0
            let pl = Self.parsePlaylist(text, base: media)
            if setup == nil {
                guard let map = pl.map, let initData = await Self.get(map),
                      let s = try? FMP4.parseInit(initData), s.video?.codec == "av01" else {
                    report("setup chunk isn't AV1", gen)
                    return
                }
                setup = s
                work.async { [self] in configure(s, gen) }
            }
            guard let setup, let last = pl.segments.last?.seq, let first = pl.segments.first?.seq else {
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            // About 8s back, like AVPlayer stands from AngelThump's edge, and
            // never older than the playlist still lists.
            if next == nil {
                next = max(first, last - 3)
                // Handed over in order by a task of its own, so a slow chunk
                // never holds up checking the playlist for the next one.
                let (stream, feed) = AsyncStream<Task<Data?, Never>>.makeStream()
                fetchQueue = feed
                Task { [weak self] in
                    for await fetch in stream {
                        let data = await fetch.value
                        guard let self, gen == self.generation else { return }
                        guard let data, let parsed = try? FMP4.parseSegment(data, init: setup) else {
                            Self.log.error("a chunk didn't arrive or didn't parse")
                            continue
                        }
                        self.work.async { self.take(parsed, gen) }
                    }
                }
            }
            if next! < first { next = first }
            for s in pl.segments where s.seq >= next! {
                // Started at once, all in parallel; one that fails gets two
                // more tries.
                fetchQueue?.yield(Task {
                    for attempt in 0..<3 {
                        if let d = await Self.get(s.url) { return d }
                        if Task.isCancelled { break }
                        try? await Task.sleep(for: .milliseconds(300 * (attempt + 1)))
                    }
                    return nil
                })
                next = s.seq + 1
            }
            try? await Task.sleep(for: .seconds(max(0.5, pl.target / 2)))
        }
    }

    // MARK: - Decoding and rendering (work queue)

    private func configure(_ setup: FMP4.Init, _ gen: Int) {
        guard gen == generation else { return }
        videoTrack = setup.video
        guard let a = setup.audio, a.codec == "mp4a", a.sampleRate > 0, a.channels > 0 else { return }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: a.sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: a.channels, mBitsPerChannel: 0, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        a.esDescriptor.withUnsafeBytes { cookie in
            _ = CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: cookie.count, magicCookie: cookie.baseAddress,
                extensions: nil, formatDescriptionOut: &fmt)
        }
        audioFormat = fmt
        audioTimescale = a.timescale
        audioTrackID = a.id
    }
    private var audioTimescale: UInt32 = 1
    private var audioTrackID: UInt32?

    private func take(_ parsed: [FMP4.Sample], _ gen: Int) {
        guard gen == generation, let videoTrack else { return }
        samples.append(contentsOf: parsed.filter { $0.trackID == videoTrack.id })
        if let id = audioTrackID, let fmt = audioFormat {
            let sound = parsed.filter { $0.trackID == id }
            if let b = Self.audioBuffer(sound, fmt, audioTimescale) { audioBuffers.append(b) }
        }
        if nextSample > 600 {
            samples.removeFirst(nextSample)
            nextSample = 0
        }
    }

    private static func audioBuffer(_ packets: [FMP4.Sample], _ fmt: CMAudioFormatDescription,
                                    _ timescale: UInt32) -> CMSampleBuffer? {
        guard let first = packets.first else { return nil }
        let total = packets.reduce(0) { $0 + $1.data.count }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: total, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: total,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        var descs: [AudioStreamPacketDescription] = []
        var offset = 0
        for p in packets {
            p.data.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                                  offsetIntoDestination: offset, dataLength: raw.count)
            }
            descs.append(AudioStreamPacketDescription(
                mStartOffset: Int64(offset), mVariableFramesInPacket: 0, mDataByteSize: UInt32(p.data.count)))
            offset += p.data.count
        }
        var out: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: packets.count,
            presentationTimeStamp: CMTime(value: first.presentationTime, timescale: CMTimeScale(timescale)),
            packetDescriptions: descs, sampleBufferOut: &out)
        return out
    }

    /// Seconds of downloaded video not decoded yet.
    private var undecoded: Double {
        guard let t = videoTrack, nextSample < samples.count else { return 0 }
        let span = samples.last!.decodeTime + Int64(samples.last!.duration) - samples[nextSample].decodeTime
        return Double(span) / Double(t.timescale)
    }

    private func pump() {
        guard decoder != nil, let track = videoTrack else { return }
        let clock = started ? sync.currentTime() : (firstTime ?? .zero)

        while let b = audioBuffers.first, audio.isReadyForMoreMediaData,
              !started || CMSampleBufferGetPresentationTimeStamp(b).seconds < clock.seconds + 4 {
            audio.enqueue(b)
            audioBuffers.removeFirst()
            audioStarted = true
        }

        // Decoded pictures wait here, not in the renderer, which only takes a
        // handful (about 8) at a time.
        while let b = decoded.first, video.isReadyForMoreMediaData {
            decoded.removeFirst()
            let pts = CMSampleBufferGetPresentationTimeStamp(b)
            // Already past: showing it would only hold up the next one.
            if started, !stalled, pts + CMSampleBufferGetDuration(b) < sync.currentTime() {
                stats.late += 1
                continue
            }
            video.enqueue(b)
            if lock.withLock({ wantsFrame }), let picture = CMSampleBufferGetImageBuffer(b) {
                lock.withLock { latestFrame = picture; wantsFrame = false }
            }
        }

        var budget = 6
        while budget > 0, !videoEnd.isValid || (videoEnd - clock).seconds < Self.decodeAhead {
            budget -= 1
            guard let pic = decodeOne() else { break }
            let ts = CMTimeScale(track.timescale)
            let pts = CMTime(value: pic.time, timescale: ts)
            let duration = CMTime(value: max(1, pic.duration), timescale: ts)
            videoEnd = pts + duration
            if firstTime == nil { firstTime = pts }
            if let b = sampleBuffer(pic.buffer, pts, duration) { decoded.append(b) }
        }

        if !started, let firstTime, videoEnd.isValid, (videoEnd - firstTime).seconds >= Self.decodeAhead - 0.05,
           audioStarted || audioFormat == nil {
            started = true
            sync.setRate(1, time: firstTime)
            let gen = generation
            DispatchQueue.main.async { [self] in if gen == generation { hasPicture = true } }
            Self.log.info("started at \(firstTime.seconds)")
        } else if started, !stalled, videoEnd.isValid, sync.currentTime() > videoEnd {
            stalled = true
            sync.rate = 0
            stats.stalls += 1
            Self.log.info("stalled, \(self.undecoded)s downloaded")
        } else if stalled, (videoEnd - sync.currentTime()).seconds >= Self.decodeAhead - 0.05,
                  undecoded >= Self.refill {
            stalled = false
            sync.rate = 1
        }

        if Date().timeIntervalSince(stats.since) >= 10 { logStats() }
    }

    private func decodeOne() -> AV1Decoder.Picture? {
        guard let decoder, let track = videoTrack else { return nil }
        let t0 = CACurrentMediaTime()
        defer { stats.decodeTime += CACurrentMediaTime() - t0 }
        while true {
            do {
                if let pic = try decoder.next() {
                    badFrames = 0
                    stats.frames += 1
                    return pic
                }
            } catch {
                badFrames += 1
                Self.log.error("decode error \(String(describing: error))")
                if badFrames > 60 { report("can't decode", generation); timer?.cancel() }
                return nil
            }
            guard nextSample < samples.count else { return nil }
            let s = samples[nextSample]
            nextSample += 1
            var data = s.data
            if !sentConfig {
                data = track.configOBUs + data
                sentConfig = true
            }
            try? decoder.feed(data, time: s.presentationTime, duration: Int64(s.duration))
        }
    }

    private func sampleBuffer(_ image: CVPixelBuffer, _ pts: CMTime, _ duration: CMTime) -> CMSampleBuffer? {
        if videoFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(videoFormat!, imageBuffer: image) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &f)
            videoFormat = f
        }
        guard let videoFormat else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: videoFormat,
                                                 sampleTiming: &timing, sampleBufferOut: &out)
        return out
    }

    /// Every 10s: how hard the decoder is working, which says how close to its
    /// limit a TV is. "cores" is the app's CPU time over the wall time.
    private func logStats() {
        let now = Date(), cpu = Self.cpuSeconds()
        let wall = now.timeIntervalSince(stats.since)
        let fps = Double(stats.frames) / wall
        let ms = stats.frames > 0 ? stats.decodeTime / Double(stats.frames) * 1000 : 0
        let behind = started ? (videoEnd - sync.currentTime()).seconds : 0
        let cores = (cpu - stats.cpu) / wall
        let line = String(format: "%.1f fps, %.1f ms waiting a picture, %.2f cores, %ld late, %ld stalls, %.2fs decoded ahead, %.1fs downloaded",
                          fps, ms, cores, stats.late, stats.stalls, behind, undecoded)
        Self.log.info("\(line, privacy: .public)")
        stats = Stats()
    }

    private static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
}

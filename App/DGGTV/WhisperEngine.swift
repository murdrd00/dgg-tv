import AVFoundation
import CryptoKit
import Foundation
import WhisperLib

/// A word of captions, at its time in the stream.
struct CaptionWord: Sendable {
    /// With its own leading space, so punctuation joins up as spoken.
    let text: String
    let start: Double
    let end: Double
}

/// Captions for TVs that can't run Apple's recognizer: OpenAI's Whisper, run
/// on the TV by whisper.cpp (see Vendor/whisper). The tiny English model is
/// small enough for an A12 to keep up with speech.
///
/// Sound comes in as it's buffered. It's cut into pieces of a few seconds,
/// at the quietest moment so a word isn't split, and each piece becomes words
/// with times. Whisper remembers the last piece's words, which keeps names
/// and sentences consistent across the cuts.
final class WhisperEngine: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                      channels: 1, interleaved: false)!

    private static let modelName = "ggml-tiny.en-q8_0.bin"
    private static let modelURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(modelName)")!
    private static let modelSHA256 = "5bc2b3860aa151a4c6e7bb095e1fcce7cf12c7b020ca08dcec0c6d018bb7dd94"
    private static let rate = 16000

    private let ctx: OpaquePointer
    private let queue = DispatchQueue(label: "com.murdrd.dggtv.whisper", qos: .userInitiated)
    private let language = strdup("en")
    /// Sound not yet turned into words, and the stream time of its first sample.
    private var samples: [Float] = []
    private var start: Double?
    private var words: (@Sendable ([CaptionWord]) -> Void)?
    /// The last few words sent, to catch a word repeated across a cut.
    private var lastSent: [String] = []

    /// Loads the model, which takes a moment: call it off the main thread.
    init?(model: URL) {
        var params = whisper_context_default_params()
        // On the processor. Whisper's graphics code wants features newer
        // than an A12's GPU has, and loading it there crashed.
        params.use_gpu = false
        params.flash_attn = false
        guard let ctx = whisper_init_from_file_with_params(model.path, params) else { return nil }
        self.ctx = ctx
    }

    deinit {
        whisper_free(ctx)
        free(language)
    }

    func onWords(_ body: @escaping @Sendable ([CaptionWord]) -> Void) {
        queue.async { self.words = body }
    }

    /// More of the stream's sound, in `format`, starting at `time`.
    func append(_ pcm: AVAudioPCMBuffer, at time: CMTime) {
        guard let channel = pcm.floatChannelData?[0], time.isNumeric else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
        let at = time.seconds
        queue.async { self.take(chunk, at: at) }
    }

    private func take(_ chunk: [Float], at time: Double) {
        // A skip toward live, or a new stream: what was waiting no longer
        // lines up, so start over from here.
        if let start, abs(start + Double(samples.count) / Double(Self.rate) - time) > 0.5 {
            samples.removeAll()
            self.start = nil
        }
        if start == nil { start = time }
        samples.append(contentsOf: chunk)
        // Fallen behind: drop the oldest rather than run ever later.
        let most = 15 * Self.rate
        if samples.count > most {
            let over = samples.count - most
            samples.removeFirst(over)
            start! += Double(over) / Double(Self.rate)
        }
        while let cut = cutPoint() {
            let piece = Array(samples[..<cut])
            let at = start!
            samples.removeFirst(cut)
            start = at + Double(cut) / Double(Self.rate)
            transcribe(piece, at: at)
        }
    }

    /// Where to end the next piece: the quietest tenth of a second between 2.5
    /// and 6 seconds in, once it's clearly a pause or there's 6 seconds.
    private func cutPoint() -> Int? {
        let frame = Self.rate / 10
        let earliest = Self.rate * 5 / 2, latest = Self.rate * 6
        guard samples.count >= earliest + frame else { return nil }
        let end = min(samples.count, latest)
        var quietest = earliest, quietestEnergy = Float.greatestFiniteMagnitude, total: Float = 0, frames = 0
        var i = earliest
        while i + frame <= end {
            var e: Float = 0
            for s in samples[i..<(i + frame)] { e += s * s }
            total += e; frames += 1
            if e < quietestEnergy { quietestEnergy = e; quietest = i }
            i += frame
        }
        let isPause = frames > 0 && quietestEnergy < 0.15 * (total / Float(frames))
        guard isPause || samples.count >= latest else { return nil }
        return quietest + frame / 2
    }

    private func transcribe(_ piece: [Float], at time: Double) {
        // Silence makes Whisper invent words ("Thank you."), so skip it.
        var energy: Float = 0
        for s in piece { energy += s * s }
        guard (energy / Float(piece.count)).squareRoot() > 0.004 else { return }

        var p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        p.n_threads = 2
        p.language = UnsafePointer(language)
        p.translate = false
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        p.print_special = false
        p.token_timestamps = true
        p.suppress_blank = true
        p.no_speech_thold = 0.6
        // Each piece on its own. Handing Whisper the last piece's words kept
        // a stuck loop going from one piece to the next ("Tesla" 40 times).
        p.no_context = true
        // A piece that comes out looping or unsure is decoded again, a little
        // less predictably. The A12 has the time: a piece takes a tenth of it.
        p.temperature_inc = 0.2
        // No one says more than about five tokens a second; a loop does.
        p.max_tokens = Int32(piece.count * 5 / Self.rate + 8)
        // Only as much of Whisper's 30-second window as the piece fills,
        // which is most of the speed-up on a small processor.
        p.audio_ctx = Int32(min(1500, piece.count * 50 / Self.rate + 64))

        // An A12 takes about a quarter of a second for three seconds of speech.
        guard piece.withUnsafeBufferPointer({ whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }) == 0 else { return }

        var found: [CaptionWord] = []
        let eot = whisper_token_eot(ctx)
        for seg in 0..<whisper_full_n_segments(ctx) {
            guard whisper_full_get_segment_no_speech_prob(ctx, seg) < 0.6 else { continue }
            let line = String(cString: whisper_full_get_segment_text(ctx, seg))
                .trimmingCharacters(in: .whitespaces)
            // "[BLANK_AUDIO]", "(music)" and the like describe, rather than say.
            guard let first = line.first, !"[(*♪".contains(first) else { continue }
            for t in 0..<whisper_full_n_tokens(ctx, seg) {
                guard whisper_full_get_token_id(ctx, seg, t) < eot else { continue }
                let text = String(cString: whisper_full_get_token_text(ctx, seg, t))
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                let data = whisper_full_get_token_data(ctx, seg, t)
                found.append(CaptionWord(text: text, start: time + Double(data.t0) / 100,
                                         end: time + Double(max(data.t1, data.t0)) / 100))
            }
        }
        let (kept, spoken) = Self.withoutRepeats(found, after: lastSent)
        guard !kept.isEmpty else { return }
        lastSent = Array((lastSent + spoken).suffix(16))
        words?(kept)
    }

    /// A word as spoken, for comparing: "Tesla," and " tesla" are the same.
    static func plain(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Whisper's habit of looping: a word or short phrase said more than twice
    /// in a row is cut back to twice, a phrase of four to eight words said
    /// twice in a row is cut back to once, and the first words of a piece go
    /// if they only repeat the end of the last.
    /// Returns what's kept, and its words in `plain` form.
    static func withoutRepeats(_ pieces: [CaptionWord], after before: [String]) -> ([CaptionWord], [String]) {
        // Tokens into words, so a phrase is compared word for word.
        var words: [[CaptionWord]] = []
        for p in pieces {
            if p.text.hasPrefix(" ") || words.isEmpty { words.append([p]) } else { words[words.count - 1].append(p) }
        }
        let key = { (w: [CaptionWord]) in plain(w.map(\.text).joined()) }
        // Checked against the words already sent too, since a loop often
        // runs on from one piece into the next. Only new words are dropped.
        var spoken = before
        var kept: [[CaptionWord]] = []
        for word in words {
            kept.append(word)
            spoken.append(key(word))
            for n in 1...8 where kept.count >= n {
                // A few words can fairly come twice ("very very"); a longer
                // phrase straight after itself is a loop.
                let times = n <= 3 ? 3 : 2
                guard spoken.count >= n * times else { continue }
                let tail = Array(spoken.suffix(n * times))
                let first = tail[0..<n]
                if (1..<times).allSatisfy({ tail[($0 * n)..<($0 * n + n)].elementsEqual(first) }) {
                    kept.removeLast(n)
                    spoken.removeLast(n)
                    break
                }
            }
        }
        for k in stride(from: min(3, before.count, kept.count), through: 1, by: -1)
        where Array(before.suffix(k)) == kept.prefix(k).map(key) {
            kept.removeFirst(k)
            break
        }
        return (kept.flatMap { $0 }, kept.map(key))
    }

    // MARK: - The model

    /// The model on this TV, downloading it the first time. tvOS may clear the
    /// cache when space runs short, in which case it comes down again.
    static func model(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "whisper", directoryHint: .isDirectory)
        let file = dir.appending(path: modelName)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appending(path: modelName + ".download")
        try? FileManager.default.removeItem(at: partial)

        let task = Box<URLSessionDownloadTask>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                let download = URLSession.shared.downloadTask(with: modelURL) { temp, response, error in
                    if let error { done.resume(throwing: error); return }
                    guard let temp, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        done.resume(throwing: URLError(.badServerResponse)); return
                    }
                    do { try FileManager.default.moveItem(at: temp, to: partial); done.resume() }
                    catch { done.resume(throwing: error) }
                }
                task.value = download
                download.resume()
                Task {
                    while download.state == .running {
                        progress(download.progress.fractionCompleted)
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                }
            }
        } onCancel: {
            task.value?.cancel()
        }

        let digest = SHA256.hash(data: try Data(contentsOf: partial, options: .alwaysMapped))
        guard digest.map({ String(format: "%02x", $0) }).joined() == modelSHA256 else {
            try? FileManager.default.removeItem(at: partial)
            throw URLError(.cannotDecodeContentData)
        }
        try FileManager.default.moveItem(at: partial, to: file)
        return file
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

import AVFoundation
import Observation
import Speech
import SwiftUI

/// Live captions, made on the TV from the stream's own sound.
///
/// AVPlayer hands over the decoded audio as it buffers it, which is ahead of
/// what's on screen (`AVPlayerItemSampleBufferOutput`, tvOS 27). A recognizer
/// on the TV turns that into words with times, so each word shows when the
/// picture reaches it, or as soon as it's ready if that's later. Apple's
/// recognizer where the TV can run it, Whisper where it can't (an A12); either
/// downloads its model once, the first time captions are on.
@MainActor @Observable
final class Captions {
    enum State: Equatable {
        case off
        /// Reading AVPlayer's audio needs tvOS 27.
        case needsNewerTV
        case downloading(Double)
        case loading
        case listening
        case failed(String)
    }

    private(set) var state: State = .off
    /// What's on screen: up to two lines, rolling up like TV captions. Words
    /// join the bottom line as they're said; a full line moves up and a new
    /// one starts, so nothing already shown moves sideways or rewraps.
    private(set) var lines: [Line] = []

    struct Line: Identifiable, Equatable { let id: Int; var text: String }

    /// Longest line, in characters, so a line never wraps in the box.
    private static let lineLength = 38
    /// A pause this long in speech starts a new line.
    private static let pauseBreak = 1.5
    /// Quiet this long clears the box.
    private static let quietClear = 4.0

    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var tick: Task<Void, Never>?
    /// Words the recognizer has settled on, oldest first.
    @ObservationIgnored private var settled: [CaptionWord] = []
    /// Apple's current guess at the words after those, replaced as it hears more.
    @ObservationIgnored private var guessing: [CaptionWord] = []
    @ObservationIgnored private let playhead = Playhead()
    @ObservationIgnored private var whisper: WhisperEngine?
    /// The stream time of the last word placed on screen, and when it ended.
    @ObservationIgnored private var placedThrough = -Double.infinity
    @ObservationIgnored private var lastEnd = -Double.infinity
    /// Stream time when a word was last placed, for late arrivals.
    @ObservationIgnored private var lastPlacedAt = -Double.infinity
    @ObservationIgnored private var nextLineID = 0

    /// Captions `item`, or stops with nil. The same item again changes nothing.
    func follow(_ item: AVPlayerItem?) {
        guard item !== self.item || (item != nil && work == nil) else { return }
        stop()
        guard let item else { return }
        self.item = item
        work = Task {
            guard #available(tvOS 27, *) else { state = .needsNewerTV; return }
            if SpeechTranscriber.isAvailable { await runApple(item) } else { await runWhisper(item) }
        }
        tick = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    func stop() {
        work?.cancel(); work = nil
        tick?.cancel(); tick = nil
        item = nil
        settled = []; guessing = []
        lines = []
        placedThrough = -.infinity; lastEnd = -.infinity; lastPlacedAt = -.infinity
        state = .off
    }

    @available(tvOS 27, *)
    private func runWhisper(_ item: AVPlayerItem) async {
        do {
            state = .downloading(0)
            let model = try await WhisperEngine.model { done in
                Task { @MainActor [weak self] in
                    if case .downloading = self?.state { self?.state = .downloading(done) }
                }
            }
            guard !Task.isCancelled else { return }
            state = .loading
            // Kept between streams: loading it again costs a second or two.
            if whisper == nil {
                whisper = await Task.detached { WhisperEngine(model: model) }.value
            }
            guard let engine = whisper else { state = .failed("the speech model didn't load"); return }
            guard !Task.isCancelled else { return }
            engine.onWords { words in
                Task { @MainActor [weak self] in self?.add(words, final: true) }
            }

            let output = Self.output(for: item, as: WhisperEngine.format)
            defer { item.remove(output) }
            state = .listening
            await Self.read(output, as: WhisperEngine.format, playhead: playhead) { pcm, time in
                engine.append(pcm, at: time)
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            state = .failed(error.localizedDescription)
        }
    }

    @available(tvOS 27, *)
    private func runApple(_ item: AVPlayerItem) async {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            await runWhisper(item); return
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults],
                                            attributeOptions: [.audioTimeRange])
        do {
            if await AssetInventory.status(forModules: [transcriber]) < .installed,
               let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                state = .downloading(0)
                let progress = request.progress
                let watch = Task { [weak self] in
                    while !Task.isCancelled {
                        self?.state = .downloading(progress.fractionCompleted)
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                }
                defer { watch.cancel() }
                try await request.downloadAndInstall()
            }
            guard !Task.isCancelled else { return }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                await runWhisper(item); return
            }

            let output = Self.output(for: item, as: format)
            defer { item.remove(output) }

            let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(400))
            let analyzer = SpeechAnalyzer(modules: [transcriber],
                                          options: .init(priority: .userInitiated, modelRetention: .lingering))
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: input)
            state = .listening

            let reader = Task.detached { [playhead] in
                await Self.read(output, as: format, playhead: playhead) { pcm, time in
                    feed.yield(AnalyzerInput(buffer: pcm, bufferStartTime: time))
                }
            }
            defer { reader.cancel(); feed.finish() }

            for try await result in transcriber.results {
                take(result)
            }
            await analyzer.cancelAndFinishNow()
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            state = .failed(error.localizedDescription)
        }
    }

    @available(tvOS 27, *)
    private static func output(for item: AVPlayerItem, as format: AVAudioFormat) -> AVPlayerItemSampleBufferOutput {
        let config = AVPlayerItemSampleBufferOutputAudioConfiguration()
        config.requestedAudioFormat = format.formatDescription
        let output = AVPlayerItemSampleBufferOutput(configuration: config)
        item.add(output)
        return output
    }

    /// Pulls the stream's audio, keeps it in the recognizer's format, and
    /// passes it on with the stream's own times. Stays at most 20 seconds
    /// ahead of the picture, which is more than a stream buffers anyway.
    @available(tvOS 27, *)
    nonisolated private static func read(_ output: AVPlayerItemSampleBufferOutput, as format: AVAudioFormat,
                                         playhead: Playhead,
                                         to deliver: (AVAudioPCMBuffer, CMTime) -> Void) async {
        var converter: AVAudioConverter?
        while !Task.isCancelled, let next = await output.nextSampleBuffer() {
            let got: (AVAudioPCMBuffer, CMTime)? = next.sampleBuffer.withUnsafeSampleBuffer { buffer in
                let frames = CMSampleBufferGetNumSamples(buffer)
                guard frames > 0, let description = CMSampleBufferGetFormatDescription(buffer) else { return nil }
                let source = AVAudioFormat(cmAudioFormatDescription: description)
                guard let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
                pcm.frameLength = AVAudioFrameCount(frames)
                guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    buffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == noErr else { return nil }
                let start = CMSampleBufferGetPresentationTimeStamp(buffer)
                if source == format { return (pcm, start) }
                if converter?.inputFormat != source { converter = AVAudioConverter(from: source, to: format) }
                guard let converter, let converted = Self.convert(pcm, with: converter) else { return nil }
                return (converted, start)
            }
            if let (pcm, start) = got {
                deliver(pcm, start)
                let at = start.seconds
                while !Task.isCancelled, at.isFinite, at - playhead.seconds > 20 {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    nonisolated private static func convert(_ pcm: AVAudioPCMBuffer, with converter: AVAudioConverter) -> AVAudioPCMBuffer? {
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return nil }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return pcm
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    private func take(_ result: SpeechTranscriber.Result) {
        var words: [CaptionWord] = []
        for run in result.text.runs {
            let piece = String(result.text[run.range].characters)
            guard !piece.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let range = run.audioTimeRange ?? result.range
            words.append(CaptionWord(text: piece, start: range.start.seconds, end: range.end.seconds))
        }
        let isFinal = result.resultsFinalizationTime >= result.range.end
        if isFinal {
            settled.removeAll { $0.start >= result.range.start.seconds }
            guessing.removeAll { $0.start < result.range.end.seconds }
        }
        add(words, final: isFinal)
    }

    /// Whole words: a piece without a leading space (the rest of a word, or
    /// punctuation) joins the one before it, so a line never splits a word.
    private func add(_ words: [CaptionWord], final: Bool) {
        var whole: [CaptionWord] = []
        for w in words {
            if let last = whole.last, !w.text.hasPrefix(" ") {
                whole[whole.count - 1] = CaptionWord(text: last.text + w.text, start: last.start, end: w.end)
            } else {
                whole.append(w)
            }
        }
        // Only words the recognizer has settled on go on screen: Apple's
        // passing guesses would make shown words change under the reader.
        guard final else { guessing = whole; return }
        settled.append(contentsOf: whole)
        if settled.count > 400 { settled.removeFirst(settled.count - 300) }
    }

    /// Places each word on screen as the picture reaches it.
    private func refresh() {
        guard let item else { return }
        let now = item.currentTime().seconds
        guard now.isFinite else { return }
        playhead.seconds = now
        var changed = lines
        for word in settled where word.start > placedThrough && word.start <= now {
            let piece = word.text
            let pause = word.start - lastEnd > Self.pauseBreak
            if changed.isEmpty || pause && !(changed.last!.text.isEmpty)
                || changed.last!.text.count + piece.count > Self.lineLength {
                changed.append(Line(id: nextLineID, text: piece.trimmingCharacters(in: .whitespaces)))
                nextLineID += 1
                if changed.count > 2 { changed.removeFirst(changed.count - 2) }
            } else {
                changed[changed.count - 1].text += piece
            }
            placedThrough = word.start
            lastEnd = word.end
            lastPlacedAt = now
        }
        if !changed.isEmpty, now - max(lastEnd, lastPlacedAt) > Self.quietClear { changed = [] }
        if changed != lines { lines = changed }
    }
}

/// The picture's time, for the audio reader off the main thread.
private final class Playhead: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    var seconds: Double {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}


/// The words, low over the picture, or what's keeping them from showing.
/// A steady box, left-aligned, so the eye stays put while lines roll up.
struct CaptionView: View {
    let captions: Captions
    private static let row: CGFloat = 44

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if let message {
                box { Text(message).foregroundStyle(.white.opacity(0.75)) }
            } else if !captions.lines.isEmpty {
                box {
                    // Two fixed rows, filled from the bottom. Rolling up moves
                    // everything together: the top line slides out past the
                    // box's top edge, which hides it, so lines never overlap.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(captions.lines) { line in
                            Text(line.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .frame(width: 760, height: Self.row, alignment: .leading)
                                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                        removal: .move(edge: .top).combined(with: .opacity)))
                        }
                    }
                    .frame(width: 760, height: Self.row * 2, alignment: .bottomLeading)
                    .clipped()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.22), value: captions.lines)
        .animation(.easeOut(duration: 0.2), value: message)
    }

    private func box<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.system(size: 34, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
            .padding(.bottom, 70)
            .transition(.opacity)
    }

    private var message: String? {
        switch captions.state {
        case .needsNewerTV: return "Captions need tvOS 27"
        case .downloading(let done): return "Downloading captions… \(Int(done * 100))%"
        case .loading: return "Starting captions…"
        case .failed(let why): return "Captions stopped: \(why)"
        case .off, .listening: return nil
        }
    }
}

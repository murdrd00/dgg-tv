import AVFoundation
import Observation
import Speech
import SwiftUI

/// Live captions, made on the TV from the stream's own sound.
///
/// AVPlayer hands over the decoded audio as it buffers it, which is ahead of
/// what's on screen (`AVPlayerItemSampleBufferOutput`, tvOS 27). Apple's
/// on-device recognizer turns that into words with times, so each word can be
/// shown when the picture reaches it rather than late. Apple downloads the
/// speech model itself, once, the first time captions are turned on.
@MainActor @Observable
final class Captions {
    enum State: Equatable {
        case off
        /// This Apple TV can't run Apple's recognizer.
        case unsupported
        /// Reading AVPlayer's audio needs tvOS 27.
        case needsNewerTV
        case downloading(Double)
        case listening
        case failed(String)
    }

    private(set) var state: State = .off
    /// The words to show now, at most two short lines.
    private(set) var text = ""

    private struct Word { let text: String; let start: Double; let end: Double }

    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var tick: Task<Void, Never>?
    /// Words the recognizer has settled on, oldest first.
    @ObservationIgnored private var settled: [Word] = []
    /// Its current guess at the words after those, replaced as it hears more.
    @ObservationIgnored private var guessing: [Word] = []
    @ObservationIgnored private let playhead = Playhead()

    /// Captions `item`, or stops with nil. The same item again changes nothing.
    func follow(_ item: AVPlayerItem?) {
        guard item !== self.item || (item != nil && work == nil) else { return }
        stop()
        guard let item else { return }
        self.item = item
        work = Task {
            if #available(tvOS 27, *) { await run(item) } else { state = .needsNewerTV }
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
        text = ""
        state = .off
    }

    @available(tvOS 27, *)
    private func run(_ item: AVPlayerItem) async {
        guard SpeechTranscriber.isAvailable else { state = .unsupported; return }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            state = .unsupported; return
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
                state = .unsupported; return
            }

            let config = AVPlayerItemSampleBufferOutputAudioConfiguration()
            config.requestedAudioFormat = format.formatDescription
            let output = AVPlayerItemSampleBufferOutput(configuration: config)
            item.add(output)
            defer { item.remove(output) }

            let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(400))
            let analyzer = SpeechAnalyzer(modules: [transcriber],
                                          options: .init(priority: .userInitiated, modelRetention: .lingering))
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: input)
            state = .listening

            let reader = Task.detached { [playhead] in
                await Self.read(output, into: feed, as: format, playhead: playhead)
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

    /// Pulls the stream's audio, keeps it in the recognizer's format, and
    /// passes it on with the stream's own times. Stays at most 20 seconds
    /// ahead of the picture, which is more than a stream buffers anyway.
    @available(tvOS 27, *)
    nonisolated private static func read(_ output: AVPlayerItemSampleBufferOutput,
                                         into feed: AsyncStream<AnalyzerInput>.Continuation,
                                         as format: AVAudioFormat, playhead: Playhead) async {
        var converter: AVAudioConverter?
        while !Task.isCancelled, let next = await output.nextSampleBuffer() {
            let input: AnalyzerInput? = next.sampleBuffer.withUnsafeSampleBuffer { buffer in
                let frames = CMSampleBufferGetNumSamples(buffer)
                guard frames > 0, let description = CMSampleBufferGetFormatDescription(buffer) else { return nil }
                let source = AVAudioFormat(cmAudioFormatDescription: description)
                guard let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
                pcm.frameLength = AVAudioFrameCount(frames)
                guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    buffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == noErr else { return nil }
                let start = CMSampleBufferGetPresentationTimeStamp(buffer)
                if source == format { return AnalyzerInput(buffer: pcm, bufferStartTime: start) }
                if converter?.inputFormat != source { converter = AVAudioConverter(from: source, to: format) }
                guard let converter, let converted = Self.convert(pcm, with: converter) else { return nil }
                return AnalyzerInput(buffer: converted, bufferStartTime: start)
            }
            if let input {
                feed.yield(input)
                let at = input.bufferStartTime?.seconds ?? 0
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
        var words: [Word] = []
        for run in result.text.runs {
            // Kept with its own spacing, so punctuation joins up as spoken.
            let piece = String(result.text[run.range].characters)
            guard !piece.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let range = run.audioTimeRange ?? result.range
            words.append(Word(text: piece, start: range.start.seconds, end: range.end.seconds))
        }
        let isFinal = result.resultsFinalizationTime >= result.range.end
        if isFinal {
            let from = result.range.start.seconds
            settled.removeAll { $0.start >= from }
            settled.append(contentsOf: words)
            guessing.removeAll { $0.start < result.range.end.seconds }
        } else {
            guessing = words
        }
        if settled.count > 400 { settled.removeFirst(settled.count - 300) }
    }

    /// What's been said up to the picture, the last couple of lines of it.
    /// Goes blank after a few quiet seconds.
    private func refresh() {
        guard let item else { return }
        let now = item.currentTime().seconds
        guard now.isFinite else { return }
        playhead.seconds = now
        let heard = (settled + guessing).filter { $0.start <= now && $0.start > now - 8 }
        guard let last = heard.last, last.end > now - 3 else {
            if !text.isEmpty { text = "" }
            return
        }
        var line = ""
        for word in heard.reversed() {
            let longer = word.text + line
            if longer.count > 84 { break }
            line = longer
        }
        line = line.trimmingCharacters(in: .whitespaces)
        if line != text { text = line }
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
struct CaptionView: View {
    let captions: Captions

    var body: some View {
        let shown = message ?? captions.text
        VStack {
            Spacer(minLength: 0)
            if !shown.isEmpty {
                Text(shown)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(message == nil ? .white : .white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: 1100)
                    .padding(.bottom, 70)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.2), value: shown.isEmpty)
    }

    private var message: String? {
        switch captions.state {
        case .unsupported: return "Captions aren't available on this Apple TV"
        case .needsNewerTV: return "Captions need tvOS 27"
        case .downloading(let done): return "Downloading captions… \(Int(done * 100))%"
        case .failed(let why): return "Captions stopped: \(why)"
        case .off, .listening: return nil
        }
    }
}

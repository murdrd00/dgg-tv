import Foundation
import Observation
import AVKit
import OSLog
import UIKit
import SwiftUI
import CoreImage
import Security
import DGGKit

/// A chat line plus its resolved badges/colour, computed once on arrival
/// rather than on every redraw — chat runs ~400 messages a minute.
struct DisplayLine: Identifiable, Hashable {
    let line: ChatLine
    let style: FlairStyle
    /// Who sent the message above: some emotes change based on it.
    var previousNick: String?
    /// An announcement from chat itself, such as a mod removing the hosted
    /// stream. It has no sender, and shows in its own highlighted box.
    var broadcast = false
    var id: UUID { line.id }
}

/// One row in the chat rail: either a message, or a cross-message emote combo.
/// What up and down are pointing at in chat, top to bottom.
enum RailFocus: Equatable {
    case pin
    case option(Int)
}

enum ChatItem: Identifiable {
    case message(DisplayLine)
    /// `embeds` is what its posters are watching, for darkening.
    case combo(id: UUID, emote: String, count: Int, embeds: Set<EmbedRef>)

    var id: UUID {
        switch self {
        case .message(let d): return d.id
        case .combo(let id, _, _, _): return id
        }
    }
}

/// Settings live in `UserDefaults`, read once at launch and written on change.
/// Anything missing or unreadable falls back to its default.
/// The Login Key signs in as the user, so it lives in the Keychain and is only
/// ever sent to chat. It's never logged or kept in UserDefaults.
private enum LoginKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.murdrd.dggtv.loginkey",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String?) {
        SecItemDelete(query as CFDictionary)
        guard let key, let data = key.data(using: .utf8) else { return }
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

private enum Saved {
    static func value<T>(_ key: String, _ fallback: T) -> T {
        UserDefaults.standard.object(forKey: key) as? T ?? fallback
    }
    static func choice<T: RawRepresentable>(_ key: String, _ fallback: T) -> T {
        (UserDefaults.standard.object(forKey: key) as? T.RawValue).flatMap(T.init) ?? fallback
    }
    static func store(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/// Holds a stream close to the newest video AVPlayer has, and works out how
/// close each stream can stand.
///
/// AVPlayer starts well back and has no setting that moves it:
/// `configuredTimeOffsetFromLive` made no difference to these streams. Once it
/// has buffered up to the edge, everything in front of it past what's needed is
/// delay and nothing else, so this skips it in one go. Asking for 1.5x did
/// nothing on these streams: the rate stayed at 1.
///
/// What it learns is kept in memory only, per stream, so hopping away and back
/// picks up where it was, and it's gone when the stream ends or the app closes.
@MainActor
final class LiveEdge {
    private static let log = Logger(subsystem: "DGGTV", category: "latency")

    /// Seconds of buffer to keep. A stream starts where most run smoothly, and
    /// goes lower for as long as it keeps playing without a stall.
    private static let startingCushion = 4.0
    private static let lowestCushion = 2.0
    private static let highestCushion = 8.0
    private static let longestFreeze: TimeInterval = 6
    /// Seconds behind before jumping, and the least time between jumps.
    private static let worthSkipping = 3.0
    private static let betweenSkips: TimeInterval = 60
    /// A little over one segment, so the buffer's low point has been seen.
    private static let samples = 5

    private struct Learned: Codable {
        var cushion = 4.0
        /// How long to go without a stall before trying less buffer. Doubles at
        /// each stall, so a stream settles rather than stalling on a schedule.
        var patience: TimeInterval = 120
        var savedAt = Date()
    }
    /// Kept for a day, so reopening the app later that night starts where the
    /// stream had settled rather than stalling its way back up. After that a
    /// streamer's connection may well be different, so it starts afresh.
    private static let memory: TimeInterval = 24 * 3600
    private static let memoryKey = "liveEdgeLearned"
    private var learned: [String: Learned] = LiveEdge.loadLearned()
    private var token = ""
    private var state = Learned() {
        didSet {
            state.savedAt = Date()
            learned[token] = state
            saveLearned()
        }
    }

    private static func loadLearned() -> [String: Learned] {
        guard let data = UserDefaults.standard.data(forKey: memoryKey),
              let all = try? JSONDecoder().decode([String: Learned].self, from: data) else { return [:] }
        return all.filter { Date().timeIntervalSince($0.value.savedAt) < memory }
    }

    private func saveLearned() {
        let fresh = learned.filter { Date().timeIntervalSince($0.value.savedAt) < Self.memory }
        if let data = try? JSONEncoder().encode(fresh) {
            UserDefaults.standard.set(data, forKey: Self.memoryKey)
        }
    }
    private var steadySince = Date()
    private var lastStall = Date.distantPast
    private var lastSkip = Date.distantPast
    /// AVPlayer reports stalls the picture never shows, which aren't worth
    /// giving up delay for, so this waits to see if the playhead really stopped.
    private var stallReported = false

    private var task: Task<Void, Never>?
    private var stalls: NSObjectProtocol?
    private weak var followed: AVPlayer?
    /// The buffer saws up and down as segments land, so its lowest point over a
    /// segment or so is what's truly spare.
    private var recent: [Double] = []

    private func ahead(_ item: AVPlayerItem) -> Double? {
        guard let range = item.loadedTimeRanges.last?.timeRangeValue else { return nil }
        return CMTimeGetSeconds(CMTimeRangeGetEnd(range)) - CMTimeGetSeconds(item.currentTime())
    }

    /// The sound dips to nothing and comes back around the jump, so a word isn't
    /// cut off and another started mid-syllable, and the view gets to hold the
    /// last frame over the new one and fade it out.
    private func skip(_ item: AVPlayerItem, by gap: Double, on player: AVPlayer) async {
        Self.log.notice("skip \(gap, format: .fixed(precision: 1))s, keeping \(self.state.cushion, format: .fixed(precision: 1))s")
        let volume = player.volume
        restoreVolume = volume
        onSkip?(true)
        await fade(player, from: volume, to: 0, over: 0.15)
        let target = CMTimeAdd(item.currentTime(), CMTime(seconds: gap, preferredTimescale: 1000))
        await item.seek(to: target, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 1000))
        // Left alone it sits on what it has until the next segment lands, which
        // loses most of what the skip gained.
        if player.currentItem === item { player.playImmediately(atRate: 1) }
        onSkip?(false)
        await fade(player, from: 0, to: volume, over: 0.3)
        player.volume = volume
        restoreVolume = nil
    }

    private func describe(_ item: AVPlayerItem, _ player: AVPlayer) -> String {
        let left = ahead(item).map { String(format: "%.1f", $0) } ?? "?"
        return "status \(player.timeControlStatus.rawValue), "
            + "waiting \(player.reasonForWaitingToPlay?.rawValue ?? "-"), "
            + "rate \(player.rate), buffer \(left)s, keepUp \(item.isPlaybackLikelyToKeepUp)"
    }

    /// A stall means this was too little buffer for this stream.
    private func stalled() {
        guard Date().timeIntervalSince(lastStall) > 5 else { return }
        lastStall = Date()
        steadySince = Date()
        state.cushion = min(state.cushion + 1, Self.highestCushion)
        state.patience = min(state.patience * 2, 1800)
        Self.log.notice("stall, now keeping \(self.state.cushion, format: .fixed(precision: 1))s")
    }

    private func tryLessBuffer() {
        guard state.cushion > Self.lowestCushion,
              Date().timeIntervalSince(steadySince) > state.patience else { return }
        steadySince = Date()
        state.cushion = max(state.cushion - 0.5, Self.lowestCushion)
        Self.log.notice("steady, trying \(self.state.cushion, format: .fixed(precision: 1))s")
    }

    /// `onStuck` runs if the picture stops for good. AVPlayer doesn't always
    /// recover from a freeze by itself, and opening the stream again does.
    /// Steps the volume, since AVPlayer has no ramp of its own for live streams.
    private func fade(_ player: AVPlayer, from: Float, to: Float, over seconds: Double) async {
        let steps = 12
        for i in 1...steps {
            try? await Task.sleep(for: .seconds(seconds / Double(steps)))
            let t = Float(i) / Float(steps)
            player.volume = from + (to - from) * t * t * (3 - 2 * t)
        }
    }
    private var restoreVolume: Float?
    /// True as a skip begins, false once playback has moved on.
    private var onSkip: ((Bool) -> Void)?

    func follow(_ item: AVPlayerItem, token: String, on player: AVPlayer,
                onSkip: @escaping (Bool) -> Void = { _ in },
                onStuck: @escaping () -> Void) {
        stop()
        self.onSkip = onSkip
        let known = learned[token]
        self.token = token
        state = known ?? Learned()
        // Settled lower before the floor went up.
        if state.cushion < Self.lowestCushion { state.cushion = Self.lowestCushion }
        followed = player
        steadySince = Date()
        lastStall = .distantPast
        lastSkip = .distantPast
        recent = []
        stalls = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stallReported = true }
        }
        task = Task { [weak self, weak player, weak item] in
            var position = item?.currentTime().seconds ?? 0
            var movedAt = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let player, let item, player.currentItem === item else { return }

                let now = item.currentTime().seconds
                if self.stallReported {
                    self.stallReported = false
                    if now < position + 0.5 { self.stalled() } else { Self.log.notice("stall that never showed") }
                }
                // Paused counts as stuck: nothing here pauses, and a player that
                // ran dry can end up there and never come back.
                if now > position + 0.1 || UIApplication.shared.applicationState != .active {
                    position = now
                    movedAt = Date()
                } else if Date().timeIntervalSince(movedAt) > Self.longestFreeze {
                    Self.log.error("stuck, reopening: \(self.describe(item, player))")
                    self.stalled()
                    onStuck()
                    return
                }

                guard player.timeControlStatus == .playing, let ahead = self.ahead(item) else { continue }
                self.tryLessBuffer()

                self.recent = (self.recent + [ahead]).suffix(Self.samples)
                let gap = (self.recent.min() ?? 0) - self.state.cushion
                // Only a real lag is worth a jump, and not often: skipping
                // under a second every 15s was more noticeable than the delay.
                guard self.recent.count == Self.samples, gap > Self.worthSkipping,
                      Date().timeIntervalSince(self.lastSkip) > Self.betweenSkips else { continue }
                await self.skip(item, by: gap, on: player)
                self.lastSkip = Date()
                self.recent = []
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        // Stopped mid-fade, the sound would stay down.
        if let restoreVolume, let followed { followed.volume = restoreVolume }
        restoreVolume = nil
        if onSkip != nil { onSkip?(false) }
        onSkip = nil
        if let stalls { NotificationCenter.default.removeObserver(stalls) }
        stalls = nil
        followed = nil
    }

    /// Streams that have ended start from scratch if they come back.
    /// Drops what's over a day old. A stream that ends keeps its entry until
    /// then, in case it's back later the same night.
    func forget(allBut live: Set<String>) {
        // Called every time the list is ranked, so it only writes when
        // something has actually aged out.
        let fresh = learned.filter { Date().timeIntervalSince($0.value.savedAt) < Self.memory }
        guard fresh.count != learned.count else { return }
        learned = fresh
        saveLearned()
    }
}

@MainActor
@Observable
final class BigscreenViewModel {

    enum Link: Equatable {
        case connecting
        case live
        case retrying(inSeconds: Int)

        var label: String {
            switch self {
            case .connecting: return "Connecting…"
            case .live: return "Live"
            case .retrying(let s): return "Reconnecting in \(s)s…"
            }
        }
    }

    var lines: [DisplayLine] = []
    /// What the rail actually draws, with combos folded in.
    var items: [ChatItem] = []
    /// Emote names, so a single-emote message can be recognised as a combo.
    var emotePrefixes: Set<String> = []
    var link: Link = .connecting
    var connected: Bool { link == .live }
    var viewerCount = 0

    // MARK: - Settings
    /// destiny.gg can split chat by what each person is watching. Every line
    /// carries `watching`, so this is just a filter.
    /// Kick only. Off plays the ordinary stream, about 15 seconds behind.
    var minimizesLatency: Bool = Saved.value("minimizesLatency", true) {
        didSet {
            Saved.store(minimizesLatency, "minimizesLatency")
            guard let selected, selected.platform == .kick else { return }
            load(selected, quality: wantsQuality)
        }
    }

    /// Zooms past black bars burned into a stream, e.g. a 4:3 show in a 16:9
    /// frame. See `BarDetector`.
    var cropsBars: Bool = Saved.value("cropsBars", true) {
        didSet { Saved.store(cropsBars, "cropsBars") }
    }

    /// Set by the view: true while a stream is open rather than the list.
    var isWatching = false {
        didSet { if isWatching != oldValue { updateCaptions() } }
    }

    /// Captions on the stream being watched; see `Captions`.
    var captionsOn: Bool = Saved.value("captionsOn", false) {
        didSet { Saved.store(captionsOn, "captionsOn"); updateCaptions() }
    }
    @ObservationIgnored let captions = Captions()

    /// Only the stream being watched, and only from AVPlayer: an AV1 stream
    /// already takes all the processor this TV has.
    func updateCaptions() {
        captions.follow(captionsOn && isWatching ? player.currentItem : nil)
    }
    /// Dims lines from people watching something else, as destiny.gg can.
    /// Saved under its old key: 2 meant this, and anything else is off.
    /// Glorp's settings sync; see `GlorpSync`.
    let glorp = GlorpSync()

    private func hiddenByGlorp(_ l: ChatLine) -> Bool {
        isIgnored(l.nick) || glorp.hides(l, me: accountName, mentionsMe: mentionsMe(l))
    }

    // People in chat

    /// Chosen from someone's card: ignored people's lines are dropped, and
    /// highlighted people's lines are marked like a mention.
    private(set) var ignored = Set(Saved.value("ignoredNicks", [String]())) {
        didSet { Saved.store(Array(ignored), "ignoredNicks") }
    }
    private(set) var highlighted = Set(Saved.value("highlightNicks", [String]())) {
        didSet { Saved.store(Array(highlighted), "highlightNicks") }
    }

    func isIgnored(_ nick: String) -> Bool { ignored.contains(nick.lowercased()) }
    func isHighlighted(_ nick: String) -> Bool { highlighted.contains(nick.lowercased()) }
    func isMe(_ nick: String) -> Bool { accountName?.lowercased() == nick.lowercased() }

    func setIgnored(_ nick: String, _ on: Bool) {
        let key = nick.lowercased()
        if on {
            ignored.insert(key)
            lines.removeAll { $0.line.nick.lowercased() == key }
            pending.removeAll { $0.line.nick.lowercased() == key }
            items.removeAll {
                if case .message(let d) = $0 { return d.line.nick.lowercased() == key }
                return false
            }
        } else {
            ignored.remove(key)
        }
    }

    func toggleHighlight(_ nick: String) {
        let key = nick.lowercased()
        if highlighted.remove(key) == nil { highlighted.insert(key) }
    }

    /// Who's said something lately, newest first, each once, with the style
    /// of their latest line.
    var recentChatters: [DisplayLine] {
        var seen = Set<String>(), out: [DisplayLine] = []
        for d in lines.reversed() where !d.broadcast && !d.line.nick.isEmpty {
            if seen.insert(d.line.nick.lowercased()).inserted { out.append(d) }
        }
        return out
    }

    /// What someone has said since the app opened, newest first.
    func said(by nick: String) -> [DisplayLine] {
        let key = nick.lowercased()
        return lines.filter { $0.line.nick.lowercased() == key && !$0.broadcast }.reversed()
    }

    func watching(_ nick: String) -> EmbedRef? { tracker.watching(nick) }

    func style(features: [String]) -> FlairStyle {
        FlairStyle.resolve(features: features, catalog: flairs, hidden: glorp.hiddenFlairs)
    }

    @ObservationIgnored private var mentionPattern: (nick: String, regex: NSRegularExpression?)?

    /// As on the site: a line that says your name, but never your own, and
    /// links don't count.
    func mentionsMe(_ l: ChatLine) -> Bool {
        guard let me = accountName, l.nick.lowercased() != me.lowercased(),
              l.text.localizedCaseInsensitiveContains(me) else { return false }
        if mentionPattern?.nick != me {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: me) + "\\b"
            mentionPattern = (me, try? NSRegularExpression(pattern: pattern, options: .caseInsensitive))
        }
        let text = l.text.split(separator: " ").map(String.init)
            .filter { !ChatText.isLink($0) }.joined(separator: " ")
        let all = NSRange(location: 0, length: (text as NSString).length)
        return mentionPattern?.regex?.firstMatch(in: text, range: all) != nil
    }

    var darkensOtherEmbeds: Bool = Saved.value("chatFilter", 0) == 2 {
        didSet { Saved.store(darkensOtherEmbeds ? 2 : 0, "chatFilter") }
    }
    var chatWidth: Double = Saved.value("chatWidth", 540) {
        didSet { Saved.store(chatWidth, "chatWidth") }
    }
    var barAutoHideSeconds: Double = Saved.value("barAutoHideSeconds", 4) {
        didSet { Saved.store(barAutoHideSeconds, "barAutoHideSeconds") }
    }
    /// The top of the slider means the bar stays up for good.
    static let barNeverHides: Double = 15
    var chatFontSize: Double = Saved.value("chatFontSize", 21) {
        didSet { Saved.store(chatFontSize, "chatFontSize") }
    }

    enum ChatSide: String, CaseIterable { case right, left
        var label: String { rawValue.capitalized }
        var next: ChatSide { self == .right ? .left : .right }
    }
    /// Overlay floats over the video; pinned shrinks the video beside an
    /// opaque chat column.
    enum ChatMode: String, CaseIterable { case overlay, pinned
        var label: String { rawValue.capitalized }
        var next: ChatMode { self == .overlay ? .pinned : .overlay }
    }
    var chatSide: ChatSide = Saved.choice("chatSide", .right) {
        didSet { Saved.store(chatSide.rawValue, "chatSide") }
    }
    var chatMode: ChatMode = Saved.choice("chatMode", .overlay) {
        didSet { Saved.store(chatMode.rawValue, "chatMode") }
    }
    /// Kept as Glorp named it, so a light theme picked in Glorp isn't
    /// written back as its dark version; see `ChatTheme`.
    var chatThemeName: String = Saved.value("chatTheme", "") {
        didSet { Saved.store(chatThemeName, "chatTheme"); themeChanges += 1 }
    }
    /// Goes up with each change of theme, so drawn lines are drawn again.
    private(set) var themeChanges = 0
    var chatTheme: ChatTheme { ChatTheme.named(chatThemeName) }
    /// Mentions and greentext in the colours of the TV's Glorp look profile,
    /// over the theme's.
    var mentionColor: UIColor {
        glorp.mentionColor.map { ChatText.uiColor(hex: $0) } ?? chatTheme.mention
    }
    var greentextColor: UIColor {
        glorp.greentextColor.map { ChatText.uiColor(hex: $0) } ?? chatTheme.green
    }
    /// Pinned chat on pure black rather than dark grey, so an OLED TV turns
    /// those pixels off.
    var oledChat: Bool = Saved.value("oledChat", false) {
        didSet { Saved.store(oledChat, "oledChat") }
    }
    /// Highlighting a row on Home plays that stream muted behind the list.
    var previewOnHome: Bool = Saved.value("previewOnHome", true) {
        didSet { Saved.store(previewOnHome, "previewOnHome") }
    }
    /// When the latency counter shows, in the top right of the video.
    /// Auto-hide comes and goes with the embed bar.
    enum LatencyCounter: Int, CaseIterable {
        case on, autoHide, off
        var label: String {
            switch self {
            case .on:       return "On"
            case .autoHide: return "Auto-hide"
            case .off:      return "Off"
            }
        }
        var next: LatencyCounter {
            LatencyCounter(rawValue: (rawValue + 1) % Self.allCases.count) ?? .off
        }
    }
    var latencyCounter: LatencyCounter = Saved.choice("latencyCounter", .off) {
        didSet { Saved.store(latencyCounter.rawValue, "latencyCounter") }
    }

    /// True when a line is about something other than what you're watching.
    func isOffTopic(_ item: ChatItem) -> Bool {
        if case .message(let d) = item, d.broadcast { return false }
        guard darkensOtherEmbeds, isWatching, let sel = selected else { return false }
        // With one thing on there's nothing else to tell apart, so chat shows
        // as normal whatever the setting. Destiny's own streams (Kick, YouTube)
        // are one thing: people on any of them are watching the same stream.
        guard Set(embeds.map { topic($0.ref) }).count > 1 else { return false }
        let mine = topic(sel)
        // Someone watching nothing in chat is nearly always watching somewhere
        // else (a TV, another tab): Destiny while he's live, otherwise the
        // main embed. They're greyed only if you're watching something else.
        // A tag for something not in the list (a stream that's ended, a
        // video no one else is on, an old pick stuck on someone) counts the
        // same: there's no choosing it here, and it greyed people whatever
        // you watched.
        let destinyOn = !(destinyLiveTokens?.isEmpty ?? true)
        let nothing = destinyOn ? "destiny" : embeds.max { $0.viewers < $1.viewers }.map { topic($0.ref) }
        let listed = Set(embeds.map { topic($0.ref) })
        func on(_ ref: EmbedRef?) -> String? {
            guard let ref, listed.contains(topic(ref)) else { return nothing }
            return topic(ref)
        }
        switch item {
        case .message(let d):
            return on(d.line.watching?.embed) != mine
        case .combo(_, _, _, let refs):
            let topics = refs.isEmpty ? [nothing] : refs.map(on)
            return !topics.contains(mine)
        }
    }

    /// What an embed shows, for telling chat apart: Destiny's live streams
    /// all count as one, anything else as itself.
    private func topic(_ ref: EmbedRef) -> String {
        destinyLiveTokens?.contains(ref.token) == true ? "destiny" : ref.token
    }

    /// A message that is EXACTLY one emote can start or extend a combo.
    private func comboToken(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.contains(" "), emotePrefixes.contains(t) else { return nil }
        return t
    }

    var embeds: [EmbedTracker.Entry] = [] {
        didSet {
            // An empty list is more likely a lost connection than every stream ending.
            guard !embeds.isEmpty else { return }
            liveEdge.forget(allBut: Set(embeds.map(\.ref.token)).subtracting(offline))
        }
    }
    /// What the player can switch between. YouTube is included even though it
    /// can't play here: landing on one offers to open it instead.
    var switchableEmbeds: [EmbedTracker.Entry] {
        embeds.filter { $0.ref.playsInApp || $0.ref.youTubeAppURL != nil }
    }

    /// YouTube embeds arrive as bare video ids. Token -> channel name.
    private(set) var channelNames: [String: String] = [:]
    /// Token -> stream title, for any platform that gives one.
    private(set) var titles: [String: String] = [:]
    /// A still of each stream from the site's list, for the Home rows.
    private(set) var previews: [String: URL] = [:]
    private var nameLookups: Set<String> = []
    /// Private or removed videos.
    private var unavailableVideos: Set<String> = []
    /// Token -> is it live, and when that was last checked.
    private var videoLive: [String: (live: Bool, checked: Date)] = [:]

    func name(for ref: EmbedRef) -> String {
        channelNames[ref.token] ?? ref.displayName
    }

    private func apply(_ s: StreamStatus, to token: String) {
        if let channel = s.channel { channelNames[token] = channel }
        if let title = s.title { titles[token] = title }
        if s.unavailable { unavailableVideos.insert(token) }
        else if s.channel != nil { unavailableVideos.remove(token) }
    }

    /// New videos shouldn't wait for the 25s check to get a name.
    private func lookUpNewVideos(_ refs: [EmbedRef]) {
        for ref in refs where ref.youTubeAppURL != nil {
            guard nameLookups.insert(ref.token).inserted else { continue }
            Task { [resolver] in
                apply(await resolver.status(ref), to: ref.token)
                tick()
            }
        }
    }

    /// When a streamer restarts, the ended stream lingers with a few viewers.
    /// A channel listed twice is the signal: only then is it worth fetching
    /// the watch pages to see which one is really live. A lone finished video
    /// stays, since a mod may have put it up for everyone to watch.
    private func hiddenDuplicates(_ refs: [EmbedRef]) -> Set<String> {
        let videos = refs.filter { $0.youTubeAppURL != nil && channelNames[$0.token] != nil }
        var hidden: Set<String> = []
        for group in Dictionary(grouping: videos, by: { channelNames[$0.token] }).values
        where group.count > 1 {
            for ref in group { checkLive(ref) }
            let live = group.filter { videoLive[$0.token]?.live == true }
            guard !live.isEmpty else { continue }
            hidden.formUnion(group.filter { videoLive[$0.token]?.live == false }.map(\.token))
        }
        return hidden
    }

    private func checkLive(_ ref: EmbedRef) {
        if let known = videoLive[ref.token],
           Date().timeIntervalSince(known.checked) < 120 { return }
        // Claimed now so the 3s tick can't start a second fetch of the page.
        videoLive[ref.token] = (videoLive[ref.token]?.live ?? false, Date())
        Task {
            let state = await YouTubeInfo.pageState(videoID: ref.path)
            if state == .unknown {
                videoLive[ref.token] = nil
                return
            }
            if state == .unavailable { unavailableVideos.insert(ref.token) }
            videoLive[ref.token] = (state == .live, Date())
            tick()
        }
    }
    var selected: EmbedRef?
    /// What was playing before returning to the list, so focus lands back on
    /// that row rather than jumping to the top.
    private(set) var lastWatched: EmbedRef?
    var streamURL: URL?
    var playerError: String?
    /// A YouTube thumbnail filling in for video. Downloaded before it's shown,
    /// and kept until something replaces it, so there's never a gap.
    private(set) var backdrop: UIImage?
    /// The last frame before a skip, held over the video and faded off it.
    private(set) var skipFrame: UIImage?
    @ObservationIgnored private let frameContext = CIContext()

    private func holdFrame(of item: AVPlayerItem) {
        guard item === player.currentItem,
              let output = item.outputs.compactMap({ $0 as? AVPlayerItemVideoOutput }).first
        else { return }
        // The output's own clock first, which is the frame on screen now; the
        // item's time as a fallback.
        let now = output.itemTime(forHostTime: CACurrentMediaTime())
        guard let buffer = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil)
                ?? output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil)
        else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cg = frameContext.createCGImage(image, from: image.extent) else { return }
        skipFrame = UIImage(cgImage: cg)
    }

    private func releaseFrame() {
        guard skipFrame != nil else { return }
        Task { @MainActor in
            // A moment for the new frame to be up underneath first.
            try? await Task.sleep(for: .seconds(0.12))
            withAnimation(.easeOut(duration: 0.35)) { skipFrame = nil }
        }
    }
    private var thumbnails: [String: UIImage] = [:]

    /// TWO players for the whole app lifetime, taking turns. The next stream
    /// loads out of sight while the current one keeps playing, then they swap,
    /// so changing streams never shows a gap. Creating one inside `body` makes
    /// a new one on every redraw, and the stream never gets past buffering.
    let players: [AVPlayer] = [BigscreenViewModel.makePlayer(), BigscreenViewModel.makePlayer()]
    /// Which one is the current stream.
    private(set) var active = 0
    /// Which one is drawn on top. Both stay fully opaque, because a hidden
    /// player may not decode: the next stream comes up underneath the current
    /// one, then the current one fades out to reveal it.
    private(set) var top = 0
    private(set) var fadingOut: Int?
    /// Whether each player has a frame to show.
    @ObservationIgnored private var displayReady = [false, false]

    func setDisplayReady(_ ready: Bool, player index: Int) {
        displayReady[index] = ready
    }
    var player: AVPlayer { players[active] }
    private var standby: AVPlayer { players[1 - active] }
    /// One beside each AVPlayer, for AV1 streams this TV can't decode in
    /// hardware. Each follows its AVPlayer's mute switch. Decoding in software
    /// takes much of the TV's processor, so only one ever runs, only while the
    /// stream is being watched, and nothing plays alongside it: no preview
    /// behind Home, and no old stream kept up while it starts.
    @ObservationIgnored let av1Players = [AV1Player(), AV1Player()]
    /// An AV1 stream picked on Home, not previewed. Selecting it loads it.
    private var heldAV1: EmbedRef?

    /// Empties a slot, whichever player was using it.
    private func empty(_ index: Int) {
        players[index].replaceCurrentItem(with: nil)
        av1Players[index].stop()
    }

    private static func makePlayer() -> AVPlayer {
        let p = AVPlayer()
        // Leave this TRUE. Setting it false starts playback before enough is
        // buffered; on a slow decoder it stalls at once and never recovers
        // (the playhead freezes a few seconds in and AVKit just reheartbeats).
        p.automaticallyWaitsToMinimizeStalling = true
        return p
    }

    /// Lines arrive in bursts (~400/min). Buffer them and flush on a timer so
    /// SwiftUI redraws a few times a second instead of per message.
    private var pending: [DisplayLine] = []
    /// Lines waiting while chat is scrolled back.
    var pendingCount: Int { pending.count }

    private let client = ChatClient()
    /// Only used when the site's feed can't be reached.
    private let tracker = EmbedTracker()
    private let embedFeed = EmbedFeed()
    private var feedTask: Task<Void, Never>?
    /// The site's list. Nil until it arrives, and the app falls back to working
    /// one out from chat until then.
    private var feedItems: [EmbedFeed.Item]?

    // MARK: - Hosting

    /// Goes where the site sends everyone: whatever the mods host, and Destiny's
    /// stream when he goes live. Only at the moment either changes, so switching
    /// away afterwards sticks. YouTube can't play here, so it never pulls the app
    /// over, which also covers his YouTube going live seconds after his Kick.
    enum HostFollowing: Int, CaseIterable {
        /// Switches by itself, like the site.
        case automatic
        /// Offers it for a few seconds, and Select takes it.
        case ask
        case off

        var label: String {
            switch self {
            case .automatic: return "Automatic"
            case .ask: return "Ask"
            case .off: return "Off"
            }
        }
        var next: HostFollowing { Self(rawValue: rawValue + 1) ?? .automatic }
    }

    var hostFollowing: HostFollowing = Saved.choice("hostFollowing", HostFollowing.automatic) {
        didSet {
            Saved.store(hostFollowing.rawValue, "hostFollowing")
            if hostFollowing != .ask { hostOffer = nil }
        }
    }

    struct HostOffer: Equatable {
        let ref: EmbedRef
        /// Destiny himself going live, rather than a host.
        let isDestiny: Bool
    }
    /// With Ask: what's on offer, for a few seconds.
    private(set) var hostOffer: HostOffer?
    @ObservationIgnored private var offerTask: Task<Void, Never>?

    /// Select while an offer is up takes it.
    func acceptHostOffer() -> Bool {
        guard let offer = hostOffer else { return false }
        withAnimation(.snappy) { hostOffer = nil }
        offerTask?.cancel()
        followedHost += 1
        select(offer.ref)
        return true
    }
    /// What the feed said last. The first of each is only noted: opening the app
    /// shouldn't pull you off what you came back to.
    private var lastHost: String??
    private var destinyLiveTokens: Set<String>?
    /// Bumped when the app followed a host, so the view can show the bar.
    private(set) var followedHost = 0

    /// What the mods are hosting, for primetime mode.
    private(set) var hostedRef: EmbedRef?
    /// Primetime mode, set by the mods: the site blocks every embed but the
    /// hosted one, and so does this app.
    private(set) var primetime = false

    /// Whether primetime keeps this from playing. With nothing hosted there's
    /// nothing it's protecting, so nothing is blocked.
    func blockedByPrimetime(_ ref: EmbedRef?) -> Bool {
        guard primetime, let ref, let host = hostedRef else { return false }
        return ref != host
    }

    #if DEBUG
    /// Dev hook: `DGGTV_TEST_BROADCAST=<text>` shows an announcement in chat.
    func runFakeBroadcast(_ text: String) {
        Task {
            try? await Task.sleep(for: .seconds(4))
            await handle(.broadcast(text: text, at: Date()))
        }
    }

    /// Dev hook: `DGGTV_TEST_PRIMETIME=#linkers/pizza` turns primetime on with
    /// that hosted, a few seconds in, after the feed has said what's real.
    func runFakePrimetime(_ host: EmbedRef) {
        Task {
            try? await Task.sleep(for: .seconds(5))
            hostedRef = host
            setPrimetime(true)
        }
    }
    #endif

    private func setPrimetime(_ on: Bool) {
        guard on != primetime else { return }
        primetime = on
        primetimeChanged()
    }

    /// Stops what's now blocked, or starts what no longer is.
    private func primetimeChanged() {
        guard let ref = selected else { return }
        if blockedByPrimetime(ref) {
            load(ref, quality: wantsQuality)
        } else if shown == nil, streamURL == nil, ref.playsInApp {
            load(ref, quality: wantsQuality)
        }
    }

    private func hosted(_ ref: EmbedRef?, name: String? = nil) {
        let token = ref?.token
        if let token, let name, !name.isEmpty, channelNames[token] != name { channelNames[token] = name }
        if hostedRef != ref {
            hostedRef = ref
            primetimeChanged()
        }
        defer { lastHost = .some(token) }
        guard let previous = lastHost, previous != token, let ref else { return }
        follow(ref, isDestiny: false)
    }

    private func destinyLive(_ refs: [EmbedRef]) {
        let now = Set(refs.map(\.token))
        defer { destinyLiveTokens = now }
        guard let before = destinyLiveTokens else { return }
        // His streams that just came on, the ones that play here, Kick first.
        let fresh = refs.filter { !before.contains($0.token) && $0.playsInApp }
            .sorted { ($0.platform == .kick ? 0 : 1) < ($1.platform == .kick ? 0 : 1) }
        // Already on one of his live streams: stay there.
        guard let target = fresh.first, !(selected.map { now.contains($0.token) } ?? false) else { return }
        follow(target, isDestiny: true)
    }

    private func follow(_ ref: EmbedRef, isDestiny: Bool) {
        guard isWatching, ref.playsInApp, ref != selected else { return }
        switch hostFollowing {
        case .automatic:
            followedHost += 1
            select(ref)
        case .ask:
            withAnimation(.snappy) { hostOffer = HostOffer(ref: ref, isDestiny: isDestiny) }
            offerTask?.cancel()
            offerTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                withAnimation(.snappy) { self?.hostOffer = nil }
            }
        case .off:
            break
        }
    }

    private func receive(_ items: [EmbedFeed.Item]) {
        feedItems = items
        // Only what's different: every write here redraws whatever reads it,
        // and the feed repeats itself every few seconds.
        for item in items {
            let token = item.ref.token
            if let name = item.name, !name.isEmpty, channelNames[token] != name { channelNames[token] = name }
            if let title = item.title, !title.isEmpty, titles[token] != title { titles[token] = title }
            if let preview = item.preview, previews[token] != preview { previews[token] = preview }
        }
        let down = Set(items.filter { $0.live == false }.map(\.ref.token))
        if down != offline { offline = down }
        takeStills(of: items.filter { $0.preview == nil && $0.live != false }.map(\.ref))
        if !checkedOnce { checkedOnce = true }
        tick()
    }
    private let resolver = StreamResolver()

    /// When each stream without a picture from the site last had one taken.
    private var stillsTaken: [String: Date] = [:]

    /// A frame from each live stream the site has no picture of, one at a time
    /// and every ten minutes at most, while Home is showing.
    private func takeStills(of refs: [EmbedRef]) {
        guard !isWatching else { return }
        let due = refs.filter {
            $0.playsInApp && (stillsTaken[$0.token].map { Date().timeIntervalSince($0) > 600 } ?? true)
        }
        guard !due.isEmpty else { return }
        for ref in due { stillsTaken[ref.token] = Date() }
        Task { [weak self] in
            for ref in due {
                guard let self, let url = try? await self.resolver.resolve(ref),
                      let still = await StreamStill.take(url, token: ref.token) else { continue }
                self.previews[ref.token] = still
            }
        }
    }
    private var flairs: [String: Flair] = [:]

    /// Flairs get added without an app update too.
    func refreshFlairs() async {
        guard await FlairCatalog.shared.refresh() else { return }
        flairs = await FlairCatalog.shared.snapshot()
    }
    private var pump: Task<Void, Never>?
    /// True while the picture is actually moving, which is what should hold
    /// off the screensaver. A stream that ends stops counting.
    private(set) var isPlaying = false
    private var playingObservers: [NSKeyValueObservation] = []

    private func updatePlaying() {
        isPlaying = player.timeControlStatus == .playing || av1Players[active].isPlaying
    }
    private let maxLines = 150

    // Signing in

    private(set) var hasLoginKey = false
    /// The name chat knows us by, once it has said.
    private(set) var accountName: String?
    private var accountChecked = false

    var accountLabel: String {
        if !hasLoginKey { return "Not signed in" }
        if let accountName { return accountName }
        return accountChecked ? "Key not accepted" : "Checking…"
    }

    // Pinned message

    private var pinned: DisplayLine?
    private var pinID = ""
    /// Hiding is per pin, as on the site: a new one always shows.
    private var hiddenPin: String = Saved.value("hiddenPin", "") {
        didSet { Saved.store(hiddenPin, "hiddenPin") }
    }

    var shownPin: DisplayLine? { pinID == hiddenPin ? nil : pinned }

    // MARK: - Posts on X

    /// When Destiny posts on X, chat shows it at the top for a while (the
    /// site's event bar). Those still up, soonest to go first.
    private(set) var xPosts: [XPost] = []
    /// The newest one up.
    var shownXPost: XPost? { xPosts.max { $0.expires < $1.expires } }
    @ObservationIgnored private var xPostExpiry: Task<Void, Never>?

    private func showXPosts(_ posts: [XPost]) {
        xPosts = posts.filter { $0.expires > Date() }.sorted { $0.expires < $1.expires }
        xPostExpiry?.cancel()
        guard let next = xPosts.first else { return }
        xPostExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.5, next.expires.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            self.showXPosts(self.xPosts)
        }
    }
    /// Something's pinned but hidden, so the small button stands in for it.
    var pinIsHidden: Bool { pinned != nil && shownPin == nil }

    private func togglePin() {
        guard pinned != nil else { return }
        hiddenPin = pinIsHidden ? "" : pinID
    }

    // What the remote points at

    /// Starts empty so that a Select pressed for something else, just as a poll
    /// appears, can't cast a vote or hide a pin.
    private(set) var railFocus: RailFocus? {
        didSet { dropPinFocusLater() }
    }
    private var railIdle: Task<Void, Never>?

    var pollFocus: Int? {
        if case .option(let i) = railFocus { return i }
        return nil
    }

    /// Set by Home while focus is over chat, where the remote works it too.
    private(set) var homeChatFocused = false
    /// True where the highlight means something.
    var railActive: Bool { isWatching || homeChatFocused }
    /// Whether there's anything in chat to go to.
    var railHasStops: Bool { !railStops.isEmpty }

    func setHomeChatFocused(_ on: Bool) {
        homeChatFocused = on
        railFocus = on ? railStops.first : nil
    }

    /// Where focus goes when what it was on has gone. Home needs a highlight
    /// for as long as focus is over chat.
    private func settleRailFocus() {
        railFocus = homeChatFocused ? railStops.first : nil
    }

    /// With chat hidden a poll still shows, but the pin goes with chat.
    var chatHidden = false {
        didSet { if chatHidden, railFocus == .pin { railFocus = nil } }
    }

    private var railStops: [RailFocus] {
        var stops: [RailFocus] = pinned == nil || chatHidden ? [] : [.pin]
        if pollTakesRemote, let poll {
            stops += poll.options.indices.map { .option($0) }
        }
        return stops
    }

    /// An up or down click, moving through the pin and any poll options. Up stops
    /// at the top, and down past the end lets go unless a poll or Home holds it.
    func moveRailFocus(_ by: Int) {
        if poll != nil { logPollState("move \(by)") }
        let stops = railStops
        guard !stops.isEmpty else { return }
        if let railFocus, let at = stops.firstIndex(of: railFocus) {
            let next = at + by
            if stops.indices.contains(next) {
                self.railFocus = stops[next]
            } else if by > 0, !pollTakesRemote, !homeChatFocused {
                self.railFocus = nil
            }
            return
        }
        if by < 0 || homeChatFocused {
            railFocus = stops.first
        } else if pollTakesRemote {
            railFocus = stops.first { $0 != .pin }
        }
    }

    /// Select. False means nothing was highlighted, so it does its usual job.
    func railSelect() -> Bool {
        if poll != nil { logPollState("select") }
        switch railFocus {
        case .pin:
            togglePin()
            dropPinFocusLater()
            return true
        case .option:
            return castVote()
        case nil:
            return false
        }
    }

    func clearRailFocus() { railFocus = nil }

    /// The up click: straight to the pin, wherever the remote was (scrolling
    /// chat, swiping embeds). With no pin, the first thing chat has.
    func focusPin() {
        let stops = railStops
        railFocus = stops.contains(.pin) ? .pin : stops.first
    }

    private func logPollState(_ what: String) {
        PollLog.add("\(what) watching=\(isWatching) homeChat=\(homeChatFocused) "
            + "focus=\(String(describing: railFocus)) takes=\(pollTakesRemote) "
            + "can=\(poll?.canVote ?? false) ended=\(poll?.ended ?? false) "
            + "myVote=\(poll?.myVote ?? 0) sent=\(String(describing: sentVote)) "
            + "left=\(Int(poll?.ends.timeIntervalSinceNow ?? 0))/\(Int(poll?.length ?? 0)) "
            + "account=\(accountName != nil)")
    }

    /// With the pin highlighted Select won't do its usual job, so don't let
    /// that linger after the remote is put down.
    private func dropPinFocusLater() {
        railIdle?.cancel()
        // On Home the highlight is where focus is, so it has to stay.
        guard railFocus == .pin, !homeChatFocused else { return }
        railIdle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, self?.railFocus == .pin else { return }
            self?.railFocus = nil
        }
    }

    // Polls

    /// What's on screen. Votes can arrive by the hundred each second, so they
    /// collect in `livePoll` and reach the screen a few times a second.
    private(set) var poll: ChatPoll?
    private var livePoll: ChatPoll?
    private var pollRefresh: Task<Void, Never>?
    private var pollHide: Task<Void, Never>?
    private var voteTimeout: Task<Void, Never>?
    /// Sent, and waiting for chat to confirm it.
    private(set) var sentVote: Int?
    private var fakePoll = false

    /// True while up, down and Select belong to the poll.
    var pollTakesRemote: Bool {
        guard let poll else { return false }
        return poll.canVote && !poll.ended && sentVote == nil
    }

    private func castVote() -> Bool {
        guard pollTakesRemote, let i = pollFocus else { return false }
        let option = i + 1
        sentVote = option
        settleRailFocus()
        if fakePoll {
            Task { await handle(.voteCounted(option: option)) }
        } else {
            client.vote(option: option)
        }
        // If it's never confirmed, let them try again.
        voteTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.sentVote = nil
        }
        return true
    }

    private func showPoll() {
        guard pollRefresh == nil else { return }
        pollRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.pollRefresh = nil
            self.poll = self.livePoll
        }
    }

    private func clearPoll() {
        pollHide?.cancel()
        pollRefresh?.cancel(); pollRefresh = nil
        voteTimeout?.cancel()
        livePoll = nil
        poll = nil
        if pollFocus != nil { settleRailFocus() }
        sentVote = nil
    }

    /// Showing `stagePoster` rather than a real stream.
    var isStaged: Bool {
        #if DEBUG
        stagePoster != nil
        #else
        false
        #endif
    }

    #if DEBUG
    /// Dev hook for screenshots: `DGGTV_STAGE=<image>` shows that picture as
    /// the stream, with sample chat, a pin and a poll, and no connection to
    /// chat at all, so no real people appear. `DGGTV_STAGE_THUMBS` is three
    /// image paths for Home's rows, separated by `|`.
    let stagePoster = ProcessInfo.processInfo.environment["DGGTV_STAGE"].flatMap(UIImage.init(contentsOfFile:))

    private func setUpStage() {
        let env = ProcessInfo.processInfo.environment
        let destiny = EmbedRef(platform: .kick, path: "destiny")
        let refs = [destiny, EmbedRef(platform: .kick, path: "anythingelse"),
                    EmbedRef(platform: .kick, path: "dggjams")]
        channelNames = [refs[0].token: "Destiny", refs[1].token: "anythingelse", refs[2].token: "dggJams"]
        titles = [refs[0].token: "memein' and streamin'",
                  refs[1].token: "News & Politics - Something Else?",
                  refs[2].token: "DGG Radio"]
        let thumbs = (env["DGGTV_STAGE_THUMBS"] ?? "").split(separator: "|").map { URL(fileURLWithPath: String($0)) }
        for (ref, url) in zip(refs, thumbs) { previews[ref.token] = url }
        embeds = zip(refs, [69_420, 636, 3]).map { EmbedTracker.Entry(ref: $0, viewers: $1) }
        selected = destiny
        link = .live
        viewerCount = 70_059
        isPlaying = true
        Task { @MainActor [weak self] in
            await FlairCatalog.shared.load()
            guard let self else { return }
            self.flairs = await FlairCatalog.shared.snapshot()
        }
    }

    /// After emotes load, so they draw.
    func stageChat() {
        guard stagePoster != nil else { return }
        let lines: [(String, [String], String)] = [
            ("couchpotato", ["flair8"], "just got here DankWave"),
            ("halfdome", ["flair127", "flair3"], "how is it this smooth"),
            ("porchlight", ["flair1"], "the big screen is so back"),
            ("nightowl", ["flair13"], "no web view btw MotherFuckinGame"),
            ("lurker", ["flair127", "flair13"], "wait this is native?? OOOO"),
            ("halfdome", ["flair127", "flair3"], "way less delay than the website"),
            ("sofaking", ["flair13", "subscriber"], ">still using the website"),
            ("chatter42", [], "who else is on the TV app DankWave"),
            ("couchpotato", ["flair8"], "polls from the couch DinkDonk"),
            ("livingroom", ["flair127"], "chat fits so well FISHIES"),
            ("remotecontrol", ["flair42"], "emotes even animate OOOO"),
        ]
        for (nick, features, text) in lines { injectTestLine(text, nick: nick, features: features) }
        for i in 0..<12 { injectTestLine("AngelThump", nick: "viewer\(i)") }
        injectTestLine("best seat in the house CINEMA", nick: "sidequest")
        injectTestLine("watching this on my TV DankWave", nick: "bluecheese", features: ["flair13"])
        runFakePin("Welcome in, be nice to each other DankWave", nick: "Bot")
        fakePoll = true
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        let now = clock.string(from: Date())
        let frame = """
        POLLSTART {"canvote":true,"myvote":0,"nick":"Bot","weighted":false,"hidden":false,\
        "start":"\(now)","now":"\(now)","time":600000,"question":"Where are you watching?",\
        "options":["Apple TV","iPhone","The website"],"totals":[9,2,2],"totalvotes":13}
        """
        if let event = FrameParser.parse(frame) { Task { await handle(event) } }
    }
    #endif

    /// Dev hook: a made-up pin through the real parser, shown on this TV only.
    func runFakePin(_ text: String, nick: String = "Destiny") {
        let body = (try? JSONSerialization.data(withJSONObject: [
            "uuid": "test-pin", "nick": nick, "features": nick == "Destiny" ? ["admin"] : ["bot"],
            "timestamp": Int64(Date().timeIntervalSince1970 * 1000), "data": text])) ?? Data()
        guard let event = FrameParser.parse("PIN " + (String(data: body, encoding: .utf8) ?? "")) else { return }
        Task { await handle(event) }
    }

    /// Dev hook: plays a made-up poll through the real parser. Votes in it go
    /// nowhere. `hidden` runs one whose results stay secret until the end.
    func runFakePoll(hidden: Bool = false) {
        fakePoll = true
        // The server's real format, including its date style.
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        let now = clock.string(from: Date())
        let start = """
        POLLSTART {"canvote":true,"myvote":0,"nick":"TEST","weighted":false,"hidden":\(hidden),\
        "start":"\(now)","now":"\(now)","time":40000,"question":"Is this poll working?",\
        "options":["Yes","No","Only on Apple TV","Ask me again later","Wait and see","Maybe","What poll?"],\
        "totals":[12,5,3,1,0,0,0],"totalvotes":21}
        """
        Task { [weak self] in
            for frame in [start] + (1...30).map({ "VOTECAST {\"vote\":\"\($0 % 3 + 1)\",\"quantity\":\($0 % 4 + 1)}" }) {
                guard let self, let event = FrameParser.parse(frame) else { return }
                await self.handle(event)
                try? await Task.sleep(for: .seconds(1))
            }
            if let self, let end = FrameParser.parse("POLLSTOP {\"totals\":[40,18,20,1,0,0,0],\"totalvotes\":79}") {
                await self.handle(end)
            }
        }
    }

    /// Nil signs out. Chat only reads who you are on connecting, so this
    /// reconnects, and starts clean because the server replays its history.
    func setLoginKey(_ key: String?) {
        let clean = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = clean?.isEmpty == false ? clean : nil
        LoginKey.save(usable)
        hasLoginKey = usable != nil
        accountName = nil
        accountChecked = false
        client.loginKey = usable
        stop()
        clearPoll()
        pending = []
        lines = []
        items = []
        connectChat()
    }

    private func connectChat() {
        pump = Task { [weak self] in
            guard let self else { return }
            // Opens the socket now. Its events wait in the stream while flairs
            // load, so the two run side by side rather than one after the other.
            // It also means a task cancelled while flairs load (signing in
            // straight after launch) can't open a second connection afterwards.
            let events = self.client.connect()
            await FlairCatalog.shared.load()
            self.flairs = await FlairCatalog.shared.snapshot()
            for await event in events {
                await self.handle(event)
            }
        }
    }

    func start() {
        if !isStaged {
            glorp.darkens = { [weak self] in self?.darkensOtherEmbeds ?? true }
            glorp.setDarkens = { [weak self] in self?.darkensOtherEmbeds = $0 }
            // Default is the site as it is, which Glorp calls "Destiny".
            glorp.theme = { [weak self] in
                let name = self?.chatThemeName ?? ""
                return name.isEmpty ? "Destiny" : name
            }
            glorp.setTheme = { [weak self] in self?.chatThemeName = $0 == "Destiny" ? "" : $0 }
            glorp.start()
        }
        guard pump == nil else { return }
        let key = LoginKey.load()
        client.loginKey = key
        hasLoginKey = key != nil
        // Dev hook: no sound at all, for testing where audio isn't welcome.
        if ProcessInfo.processInfo.environment["DGGTV_SILENT"] != nil {
            players.forEach { $0.volume = 0 }
        }
        // Declaring this as playback is what tvOS expects of a video app.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        zip(av1Players, players).forEach { $0.mirror($1) }
        playingObservers = players.map {
            $0.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.updatePlaying() }
            }
        }
        // Diagnostic hook: DGGTV_TEST_STREAM=<url> plays a known-good stream
        // instead of a resolved embed, to separate "our stream is broken"
        // from "this device can't render video at all".
        if let t = ProcessInfo.processInfo.environment["DGGTV_TEST_STREAM"],
           let u = URL(string: t) {
            testMode = true
            streamURL = u
            player.replaceCurrentItem(with: AVPlayerItem(url: u))
            player.play()
        }
        #if DEBUG
        if stagePoster != nil {
            setUpStage()
            return
        }
        #endif
        connectChat()
        feedTask = Task { [weak self, embedFeed] in
            for await update in embedFeed.updates() {
                switch update {
                case .embeds(let items): self?.receive(items)
                case .hosting(let ref, let name): self?.hosted(ref, name: name)
                case .primetime(let on): self?.setPrimetime(on)
                case .destinyLive(let refs): self?.destinyLive(refs)
                }
            }
        }
    }

    func stop() {
        pump?.cancel(); pump = nil
        client.disconnect()
    }

    /// Replayed lines get new ids, so this is what says they're the same line.
    private static func fingerprint(_ l: ChatLine) -> String {
        "\(l.nick)|\(l.at.timeIntervalSince1970)|\(l.text)"
    }

    /// Back from the background, where the socket may have died unnoticed.
    func foregrounded() {
        client.reconnectIfStale()
    }

    private func display(_ l: ChatLine) -> DisplayLine {
        DisplayLine(line: l, style: FlairStyle.resolve(features: l.features,
                                                       catalog: flairs,
                                                       hidden: glorp.hiddenFlairs))
    }

    private func append(_ new: [DisplayLine]) {
        for dl in new { appendOne(dl) }
        lines.append(contentsOf: new)
        // A little at a time. Dropping lines in big batches is a large sudden
        // change to the list, which slower Apple TVs may show as chat blinking out.
        // New lines only arrive while chat is following, so this can't move
        // something being read.
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        if items.count > maxLines { items.removeFirst(items.count - maxLines) }
    }

    /// destiny.gg folds consecutive single-emote messages — from ANY users —
    /// into one counter line and drops the usernames entirely.
    private func appendOne(_ dl: DisplayLine) {
        if !dl.broadcast, let token = comboToken(dl.line.text), let last = items.last {
            switch last {
            case .combo(let id, let emote, let n, let embeds) where emote == token:
                items[items.count - 1] = .combo(
                    id: id, emote: emote, count: n + 1,
                    embeds: embeds.union([dl.line.watching?.embed].compactMap { $0 }))
                return
            case .message(let prev) where comboToken(prev.line.text) == token:
                // Two in a row: replace the first message with a combo of 2.
                items[items.count - 1] = .combo(
                    id: UUID(), emote: token, count: 2,
                    embeds: Set([prev.line.watching?.embed, dl.line.watching?.embed].compactMap { $0 }))
                return
            default:
                break
            }
        }
        var line = dl
        if case .message(let above)? = items.last { line.previousNick = above.line.nick }
        items.append(.message(line))
    }

    private func handle(_ event: ChatEvent) async {
        switch event {
        case .connected:
            link = .live
        case .me(let nick):
            accountName = nick
            accountChecked = true

        case .pin(let id, let line):
            pinID = id
            pinned = line.map(display)
            if line == nil, railFocus == .pin { settleRailFocus() }

        case .pollStart(let new):
            clearPoll()
            livePoll = new
            poll = new

        case .voteCast(let option, let quantity):
            guard var p = livePoll else { break }
            if !p.hidden, p.totals.indices.contains(option - 1) {
                p.totals[option - 1] += quantity
            }
            p.votes += quantity
            livePoll = p
            showPoll()

        case .voteCounted(let option):
            voteTimeout?.cancel()
            sentVote = nil
            guard var p = livePoll else { break }
            p.canVote = false
            p.myVote = option
            livePoll = p
            poll = p

        case .pollStop(let totals, let votes):
            guard var p = livePoll else { break }
            p.ended = true
            if p.hidden, let totals, totals.count == p.options.count {
                p.hidden = false
                p.totals = totals
                p.votes = votes ?? p.votes
            }
            pollRefresh?.cancel(); pollRefresh = nil
            livePoll = p
            poll = p
            if pollFocus != nil { settleRailFocus() }
            // The same seven seconds the site leaves the result up.
            pollHide = Task { [weak self] in
                try? await Task.sleep(for: .seconds(7))
                guard !Task.isCancelled else { return }
                self?.clearPoll()
            }
        case .disconnected:
            link = .connecting
            // The site does this too, or it could sit there forever.
            clearPoll()
        case .reconnecting(_, let secs):
            link = .retrying(inSeconds: max(1, Int(secs.rounded())))

        case .names(let count, let users):
            // Check liveness as soon as we know what is out there, instead of
            // waiting for the periodic timer — the list showed dead channels
            // as live for the first several seconds.
            defer { refreshLiveness() }
            // Every connected user carries `watching`, so the embed list is
            // fully populated the instant we connect.
            viewerCount = count
            tracker.seed(users: users)
            // Force past the throttle. HISTORY arrives first and calls
            // refreshEmbeds() with an empty tracker, which starts the 2s
            // window; NAMES then lands inside it, gets throttled, and the
            // embed list stays empty with nothing ever selected.
            tick()

        case .history(let old):
            // Server replays recent lines, so chat opens full instead of blank.
            for l in old { tracker.observe(l) }
            // Chat reconnects often, and each time the server replays lines
            // already on screen. Replayed lines get new ids, so adding them
            // again rebuilt every row and restarted every emote.
            let seen = Set((lines + pending).map { Self.fingerprint($0.line) })
            let fresh = old.filter { !seen.contains(Self.fingerprint($0)) && !hiddenByGlorp($0) }.map(display)
            // Anything new queues like any other line, so it can't move what's
            // being read. Only an empty chat takes it straight away.
            if lines.isEmpty { append(fresh) } else { pending.append(contentsOf: fresh) }
            refreshEmbeds()

        case .userUpdate(let u):
            tracker.update(u)

        case .message(let l):
            // Traffic means we are live, whatever the delegate reported.
            if link != .live { link = .live }
            tracker.observe(l)
            if !hiddenByGlorp(l) { pending.append(display(l)) }

        case .moderated(let nick, _):
            // Match the web client: a muted/banned user's messages disappear.
            let target = nick.lowercased()
            lines.removeAll { $0.line.nick.lowercased() == target }
            pending.removeAll { $0.line.nick.lowercased() == target }
            items.removeAll {
                if case .message(let d) = $0 {
                    return d.line.nick.lowercased() == target
                }
                return false
            }

        // NAMES only gives the count on connecting, so these keep it current.
        case .join:
            viewerCount += 1
        case .quit:
            viewerCount = max(0, viewerCount - 1)

        case .xpost(let post):
            showXPosts(xPosts.filter { $0.id != post.id } + [post])
        case .xposts(let posts):
            showXPosts(posts)
        case .broadcast(let text, let at):
            guard !text.isEmpty else { break }
            var line = display(ChatLine(nick: "", features: [], text: text, at: at, watching: nil))
            line.broadcast = true
            pending.append(line)

        case .unhandled, .protocolError:
            break
        }
    }

    /// Tokens known to be offline. Only ever holds embeds we positively
    /// confirmed are down — an unreachable check leaves them visible.
    private(set) var offline: Set<String> = []
    /// Tokens confirmed LIVE. With hide-offline on we show only these, so a
    /// channel can't appear and then vanish a moment later once its check
    /// comes back — which is what made PRSEK and xQc pop in and out.
    private(set) var confirmedLive: Set<String> = []
    private(set) var checkedOnce = false
    private var livenessRun: Task<Void, Never>?

    /// Re-checked periodically; one request per Kick/Twitch embed.
    func refreshLiveness() {
        if isStaged { return }
        // The site's list already knows, so there's nothing to check.
        guard feedItems == nil, livenessRun == nil else { return }
        let refs = tracker.ranked().map(\.ref)
        livenessRun = Task { [resolver] in
            var down: Set<String> = []
            var up: Set<String> = []
            var found: [String: StreamStatus] = [:]
            await withTaskGroup(of: (String, StreamStatus).self) { group in
                for r in refs {
                    group.addTask { (r.token, await resolver.status(r)) }
                }
                for await (token, status) in group {
                    found[token] = status
                    if status.live == false { down.insert(token) }
                    if status.live == true { up.insert(token) }
                }
            }
            // A newer check replaced this one, and its results are the ones
            // to keep. Clearing `livenessRun` here would orphan that check.
            guard !Task.isCancelled else { return }
            for (token, status) in found { self.apply(status, to: token) }
            self.offline = down
            // Anything we couldn't check stays visible rather than vanishing.
            self.confirmedLive = up.union(refs.map(\.token)
                                            .filter { !down.contains($0) && !up.contains($0) })
            self.checkedOnce = true
            self.livenessRun = nil
            self.tick()
        }
    }

    private var lastRank = Date.distantPast
    private func refreshEmbeds() {
        if isStaged { return }
        // Re-ranking on every message would be wasteful at 400/min.
        guard Date().timeIntervalSince(lastRank) > 2 else { return }
        lastRank = Date()
        if let feedItems {
            // A finished YouTube video stays: a mod may have put it up on purpose.
            show(feedItems
                .filter { $0.live != false || $0.ref.platform == .youtube }
                .map { EmbedTracker.Entry(ref: $0.ref, viewers: $0.watching) })
            return
        }
        let all = tracker.ranked()
        lookUpNewVideos(all.map(\.ref))
        let hidden = unavailableVideos.union(hiddenDuplicates(all.map(\.ref)))
        let ranked = all.filter { !hidden.contains($0.ref.token) }
        // Offline channels are never listed. Before the first check nothing
        // is known, so show everything rather than an empty list.
        show(checkedOnce
            ? ranked.filter { confirmedLive.contains($0.ref.token) }
            : ranked)

        // No auto-select: the app opens on the embed list and the user picks.
    }

    /// The list is ranked every few seconds and is usually the same as before.
    /// Setting it regardless redrew Home and the embed bar each time.
    private func show(_ list: [EmbedTracker.Entry]) {
        if list != embeds { embeds = list }
    }

    func tick() { lastRank = .distantPast; refreshEmbeds() }

    /// Manual refresh from the home screen: re-rank and re-check liveness.
    func refreshNow() {
        lastRefresh = Date()
        nameLookups = Set(channelNames.keys)
        tick()
        livenessRun?.cancel()
        livenessRun = nil
        refreshLiveness()
    }

    private(set) var lastRefresh = Date.distantPast

    /// Dev hook: inject a synthetic line so animation can be tested without
    /// waiting for chat to happen to use an animated emote.
    func injectTestLine(_ text: String, nick: String = "TEST", features: [String] = []) {
        let line = ChatLine(nick: nick, features: features, text: text,
                            at: Date(), watching: nil)
        append([display(line)])
    }

    /// Called ~8x a second by the view.
    func flush() {
        guard !pending.isEmpty else { return }
        append(pending)
        pending.removeAll(keepingCapacity: true)
    }

    /// Surface stalls and failures instead of showing a silent black screen.
    private var stallObservers: [NSObjectProtocol] = []

    private func watchPlayback(_ item: AVPlayerItem) {
        stallObservers.forEach(NotificationCenter.default.removeObserver)
        stallObservers.removeAll()

        let nc = NotificationCenter.default
        stallObservers.append(nc.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.stalls += 1
                    self?.stalledAtBest(item)
                }
            })
        stallObservers.append(nc.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.streamDropped(item) }
            })
    }

    /// Kick streams are offered only their best quality (see `LiveLoader`). One
    /// that stalls three times in two minutes gets every quality back, so a
    /// connection that really can't keep up drops to a lower one.
    private func stalledAtBest(_ item: AVPlayerItem) {
        guard item === player.currentItem, let ref = selected, ref == shown,
              liveLoaders[active] != nil, !allQualities.contains(ref.token) else { return }
        bestStalls = bestStalls.filter { Date().timeIntervalSince($0) < 120 } + [Date()]
        guard bestStalls.count >= 3 else { return }
        bestStalls = []
        allQualities.insert(ref.token)
        load(ref, quality: wantsQuality)
    }
    private var bestStalls: [Date] = []
    private var allQualities: Set<String> = []

    /// A stream died while on screen, usually a network blip or the source
    /// restarting. The last frame stays up while it reloads, so one drop passes
    /// as a pause. A second soon after means it really has gone.
    private func streamDropped(_ item: AVPlayerItem) {
        guard item === player.currentItem, let ref = selected, ref == shown else { return }
        guard Date().timeIntervalSince(lastDropRetry) > 30 else {
            fail(Self.wontPlay)
            return
        }
        lastDropRetry = Date()
        load(ref, quality: wantsQuality)
    }
    private var lastDropRetry = Date.distantPast

    /// The picture froze and AVPlayer isn't getting it back. Reopening clears it,
    /// so that's tried a few times before calling the stream dead.
    private func reopenStuck(_ item: AVPlayerItem) {
        guard item === player.currentItem, let ref = selected, ref == shown else { return }
        stuckReopens = stuckReopens.filter { Date().timeIntervalSince($0) < 120 } + [Date()]
        guard stuckReopens.count <= 3 else {
            stuckReopens = []
            fail(Self.wontPlay)
            return
        }
        load(ref, quality: wantsQuality)
    }
    private var stuckReopens: [Date] = []

    /// Select while a stream plays: opens it fresh, as hopping to another
    /// embed and back did, for a picture that froze or fell behind. What's on
    /// screen stays until the new one has a picture.
    func reloadStream() {
        guard let ref = selected, ref == shown, playerError == nil, ref.playsInApp else { return }
        reloading = true
        load(ref, quality: wantsQuality)
    }
    /// The bar shows the reload as loading, the same as a switch.
    private var reloading = false

    /// Select on the error screen.
    func retryStream() {
        guard playerError != nil, let ref = selected else { return }
        load(ref, quality: wantsQuality)
    }

    private static let wontPlay = "This stream wouldn't play."
    private static let offlineMessage = "This stream is offline."

    private static func explain(_ error: Error) -> String {
        if case ResolveError.offline = error { return offlineMessage }
        if case ResolveError.unsupported(let platform) = error { return unsupported(platform) }
        return wontPlay
    }

    /// Rumble hands out its streams only to a browser that passes Cloudflare's
    /// bot check, which this app doesn't attempt, so it has no stream to play.
    private static func unsupported(_ platform: EmbedRef.Platform) -> String {
        "\(platform.rawValue.capitalized) streams can't play in this app."
    }

    // MARK: - A stream that's down

    var errorIsOffline: Bool { playerError == Self.offlineMessage }
    /// Sent as AV1, which this hardware can't decode. Still retried, in case
    /// the streamer switches back.
    var errorIsAV1: Bool { playerError == Self.av1Message }
    private static let av1Message = "This stream is in AV1, which this Apple TV can't play."
    /// A platform it can't play at all, so trying again won't help.
    var errorIsUnplayable: Bool {
        guard let ref = selected, !ref.playsInApp else { return false }
        return playerError == Self.unsupported(ref.platform)
    }
    /// When the error screen next tries again by itself. Streams come back from
    /// crashes and restarts, and nobody should have to keep pressing Select.
    private(set) var retryAt: Date?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    private var retryCounts: [String: Int] = [:]
    /// Streamers' pictures, for the error screen.
    private(set) var avatars: [String: UIImage] = [:]

    private func scheduleRetry() {
        guard let ref = selected, !errorIsUnplayable else { return }
        let n = retryCounts[ref.token, default: 0]
        retryCounts[ref.token] = n + 1
        // Offline is checked at a steady pace; a failure backs off.
        let delay = errorIsOffline ? 30 : min(10 * pow(2, Double(n)), 60)
        let at = Date().addingTimeInterval(delay)
        retryAt = at
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            // Not retried from Home, and then the countdown has nothing to
            // count to. Left in the past, it crashed the error screen.
            self.retryAt = nil
            guard self.playerError != nil, self.selected == ref, self.isWatching else { return }
            self.load(ref, quality: self.wantsQuality)
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
        retryAt = nil
    }

    private func loadAvatar(_ ref: EmbedRef) {
        guard avatars[ref.token] == nil else { return }
        Task { [resolver] in
            guard let url = await resolver.avatar(ref),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data) else { return }
            avatars[ref.token] = image
        }
    }

    var stalls = 0
    private var testMode = false

    // MARK: - Remote

    func step(_ delta: Int) {
        let list = switchableEmbeds
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { $0.ref == selected } ?? 0
        // Stops at the ends: going past the busiest shouldn't land on the quietest.
        let next = idx + delta
        guard list.indices.contains(next) else { return }
        select(list[next].ref)
    }

    /// The stream on screen, which lags `selected` while the next one loads.
    private var shown: EmbedRef?
    /// Picked but not on screen yet: the old stream keeps playing until the new
    /// one has a picture, which for a stream that's down can take minutes.
    var switching: Bool {
        guard let selected, selected.youTubeAppURL == nil, playerError == nil, heldAV1 == nil else { return false }
        return selected != shown || reloading
    }
    private var wantsMuted = false
    private var wantsQuality = BigscreenViewModel.fullBitRate
    /// Bumped by every change of stream, so a slow load can see it was replaced.
    private var loadID = 0

    func stopPlayback() {
        selected = nil
        playerError = nil
        backdrop = nil
        clearPicture()
    }

    private func clearPicture() {
        reloading = false
        loadID += 1
        players.indices.forEach(empty)
        streamURL = nil
        shown = nil
        settleLayers()
        updateCaptions()
    }

    private func settleLayers() {
        top = active
        fadingOut = nil
    }

    /// Muted and low bitrate: it sits blurred behind the list, so full quality
    /// would be wasted decoding.
    func preview(_ ref: EmbedRef) {
        guard ref != selected else { return }
        wantsMuted = true
        load(ref, quality: Self.previewBitRate)
    }

    /// Watch it properly. If it's already previewing this just turns the sound
    /// and quality up, with no reload, which is what makes entering seamless.
    func select(_ ref: EmbedRef) {
        wantsMuted = false
        // One that failed is opened again: left on Home, its own retry stops,
        // so picking it used to bring back the same error with nothing trying.
        guard ref == selected, playerError == nil, heldAV1 != ref else {
            load(ref, quality: Self.fullBitRate)
            return
        }
        wantsQuality = Self.fullBitRate
        // Otherwise it's still loading, and these apply when it appears.
        if shown == ref {
            player.isMuted = false
            player.currentItem?.preferredPeakBitRate = peak(wantsQuality, rewritten: liveLoaders[active] != nil)
            // A Kick preview has every quality; reopen it with only the best,
            // behind the picture already playing.
            if let loader = liveLoaders[active], !loader.bestOnly, !allQualities.contains(ref.token) {
                load(ref, quality: Self.fullBitRate)
            }
        }
    }

    /// Menu from the player.
    func leavePlayer() {
        lastWatched = selected
        guard previewOnHome, !av1Players[active].isPlaying else {
            stopPlayback()
            return
        }
        wantsMuted = true
        wantsQuality = Self.previewBitRate
        player.isMuted = true
        player.currentItem?.preferredPeakBitRate = peak(wantsQuality, rewritten: liveLoaders[active] != nil)
    }

    /// Keeps `selected`, so `resume` can bring the same stream back at the
    /// live edge rather than picking up minutes behind.
    func suspend() {
        clearPicture()
    }

    func resume() {
        // Nothing plays through the relay while away, so it can be replaced
        // safely; one left over from before the TV slept may not answer.
        ChunkRelay.shared.restart()
        guard let ref = selected, shown == nil else { return }
        // Back after a while, a stream that has ended isn't worth an error
        // screen: the list says more about who's on.
        if isWatching, offline.contains(ref.token) {
            awayStreamGone += 1
            return
        }
        load(ref, quality: wantsQuality)
        resumeLoadID = loadID
    }

    /// Bumped when the stream being watched won't come back after the app was
    /// away, so the view goes to Home.
    private(set) var awayStreamGone = 0
    /// The load `resume` started. Anything picked since has a newer id.
    private var resumeLoadID = -1

    private static let previewBitRate: Double = 1_500_000
    private static var fullBitRate: Double {
        #if targetEnvironment(simulator)
        // The simulator decodes in software and cannot keep up with 1080p60,
        // so cap it here only. Real hardware stays unlimited and AVPlayer
        // picks the best rendition on its own.
        2_500_000
        #else
        0
        #endif
    }

    /// Loads into the hidden player. What's on screen stays until this is
    /// actually running, and only a failure leaves nothing to show.
    private func load(_ ref: EmbedRef, quality: Double) {
        #if DEBUG
        if stagePoster != nil { selected = ref; shown = ref; return }
        #endif
        selected = ref
        playerError = nil
        heldAV1 = nil
        cancelRetry()
        wantsQuality = quality
        if blockedByPrimetime(ref) {
            clearPicture()
            loadAvatar(ref)
            return
        }
        loadID += 1
        let id = loadID
        settleLayers()
        let nextIndex = 1 - active
        let next = standby
        empty(nextIndex)
        // A software-decoded stream doesn't stay up while the next one loads.
        if av1Players[active].isPlaying {
            av1Players[active].stop()
            updatePlaying()
        }
        displayReady[nextIndex] = false

        guard ref.youTubeAppURL == nil else {
            player.isMuted = true
            Task {
                let image = await thumbnail(ref)
                guard id == loadID else { return }
                if let image { backdrop = image }
                // Fading in over the video, which can go once it's covered.
                // With no thumbnail it goes anyway: the last stream was left
                // playing, muted, under a screen saying this one can't play.
                try? await Task.sleep(for: .seconds(0.5))
                if id == loadID { clearPicture() }
            }
            return
        }

        Task { [resolver] in
            do {
                let url = try await resolver.resolve(ref)
                guard id == loadID else { return }
                // Rewritten playlists are what get Kick's delay down. If one
                // ever fails, this stream goes back to the plain one.
                let lowLatency = ref.platform == .kick && minimizesLatency
                    && !plainStreams.contains(ref.token)
                // Previews stay cheap: they can pick any quality.
                let loader = lowLatency
                    ? LiveLoader(bestOnly: quality != Self.previewBitRate && !allQualities.contains(ref.token))
                    : nil
                liveLoaders[nextIndex] = loader
                if ref.platform == .angelthump, !StreamFormat.deviceDecodesAV1,
                   await StreamFormat.isAV1(master: url) {
                    guard id == loadID else { return }
                    liveLoaders[nextIndex] = nil
                    guard quality != Self.previewBitRate else {
                        // On Home: no preview, just the list's own backdrop.
                        clearPicture()
                        heldAV1 = ref
                        return
                    }
                    await playAV1(ref, url: url, slot: nextIndex, id: id)
                    return
                }
                // AngelThump has one quality, so chunks come several at a time
                // to keep ahead; see `ChunkRelay`. Plain again if that fails.
                let relayed = ref.platform == .angelthump && !plainStreams.contains(ref.token)
                    ? await ChunkRelay.shared.url(for: url) : nil
                guard id == loadID else { return }
                let item = loader.map { AVPlayerItem(asset: $0.asset(for: url)) }
                    ?? AVPlayerItem(url: relayed ?? url)
                item.preferredPeakBitRate = peak(quality, rewritten: lowLatency)
                // Rewritten streams buffer all the way to the edge, so one skip
                // can see the whole distance. With 4 it took several small ones.
                // AngelThump has one quality and slow-starting segments, so 4s
                // was a single segment of reserve and it stalled. Delay is the
                // same either way: this is only how much is held in hand.
                item.preferredForwardBufferDuration =
                    lowLatency || ref.platform == .angelthump ? 30 : 4
                // Lets a skip hold its last frame over the jump.
                if lowLatency {
                    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                    item.add(output)
                }
                next.isMuted = true
                next.replaceCurrentItem(with: item)
                next.play()
                watchPlayback(item)
                if ref.platform == .angelthump {
                    await standBack(item, on: next, id: id)
                }

                let deadline = Date().addingTimeInterval(15)
                while !displayReady[nextIndex], item.status != .failed, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                    guard id == loadID else { return }
                }
                guard id == loadID else { return }
                if item.status == .failed, ref.platform == .angelthump, !StreamFormat.deviceDecodesAV1,
                   await StreamFormat.isAV1(master: url) {
                    guard id == loadID else { return }
                    fail(Self.av1Message)
                } else if item.status == .failed, lowLatency || relayed != nil {
                    plainStreams.insert(ref.token)
                    load(ref, quality: quality)
                } else if item.status == .failed {
                    fail(Self.wontPlay)
                } else if !displayReady[nextIndex], !isWatching {
                    // No picture yet: stay on the one we have. A stream being
                    // watched still goes ahead, for its audio.
                    fail("no picture")
                } else {
                    if lowLatency {
                        liveEdge.follow(item, token: ref.token, on: next, onSkip: { [weak self, weak item] starting in
                            guard let self else { return }
                            if starting, let item { self.holdFrame(of: item) } else { self.releaseFrame() }
                        }) { [weak self, weak item] in
                            if let item { self?.reopenStuck(item) }
                        }
                    } else {
                        liveEdge.stop()
                    }
                    reveal(ref, url: url, id: id)
                }
            } catch {
                guard id == loadID else { return }
                fail(Self.explain(error))
            }
        }
    }

    /// Behind the list, what's on screen stays up, and selecting the row later
    /// tries again. While watching, the error needs showing.
    private func fail(_ message: String) {
        if isWatching, loadID == resumeLoadID {
            resumeLoadID = -1
            clearPicture()
            awayStreamGone += 1
            return
        }
        guard isWatching else {
            empty(1 - active)
            selected = shown
            return
        }
        clearPicture()
        playerError = message
        scheduleRetry()
        if let selected { loadAvatar(selected) }
    }

    private var liveLoaders: [LiveLoader?] = [nil, nil]

    /// An AV1 stream, decoded in software. See `AV1Player`.
    private func playAV1(_ ref: EmbedRef, url: URL, slot: Int, id: Int) async {
        let av1 = av1Players[slot]
        // What's on screen goes first, so nothing else is decoding meanwhile.
        empty(1 - slot)
        updatePlaying()
        players[slot].isMuted = true
        av1.play(master: url) { [weak self] in self?.av1Dropped(slot: slot) }
        let deadline = Date().addingTimeInterval(15)
        while !av1.hasPicture, !av1.failed, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            guard id == loadID else { return }
        }
        guard id == loadID else { return }
        if !av1.hasPicture {
            av1.stop()
            fail(av1.failed ? Self.wontPlay : "no picture")
            return
        }
        liveEdge.stop()
        reveal(ref, url: url, id: id)
    }

    /// The same as `streamDropped`, for an AV1 stream on screen.
    private func av1Dropped(slot: Int) {
        guard slot == active, let ref = selected, ref == shown else { return }
        guard Date().timeIntervalSince(lastDropRetry) > 30 else {
            fail(Self.wontPlay)
            return
        }
        lastDropRetry = Date()
        load(ref, quality: wantsQuality)
    }

    /// AngelThump has one quality, so a slow connection can't drop to a lower
    /// one: the only protection is video already in hand. It keeps about 12s
    /// and AVPlayer starts about 6s back, so this moves it to about 10s back,
    /// near the oldest it has, before it's shown. A stall later only adds to it.
    private func standBack(_ item: AVPlayerItem, on player: AVPlayer, id: Int) async {
        let deadline = Date().addingTimeInterval(8)
        while item.status != .readyToPlay || item.seekableTimeRanges.isEmpty {
            guard id == loadID, item.status != .failed, Date() < deadline else { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let range = item.seekableTimeRanges.last?.timeRangeValue else { return }
        let start = range.start.seconds, end = range.end.seconds
        // Not right at the oldest chunk, which is about to be dropped.
        let target = max(start + 2.5, end - 10)
        guard target.isFinite, target < player.currentTime().seconds - 1 else { return }
        await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
    }

    /// Rewritten playlists state their bitrates scaled down, so a cap has to be too.
    private func peak(_ quality: Double, rewritten: Bool) -> Double {
        rewritten ? quality / LiveLoader.bitrateScale : quality
    }
    private var plainStreams: Set<String> = []
    @ObservationIgnored private let liveEdge = LiveEdge()

    private func thumbnail(_ ref: EmbedRef) async -> UIImage? {
        if let hit = thumbnails[ref.token] { return hit }
        for url in ref.youTubeThumbnailURLs {
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage(data: data) else { continue }
            thumbnails[ref.token] = image
            return image
        }
        return nil
    }

    /// Swaps the hidden player to the front.
    private func reveal(_ ref: EmbedRef, url: URL, id: Int) {
        retryCounts[ref.token] = nil
        let outgoing = player
        let outgoingIndex = active
        fadingOut = active
        active = 1 - active
        streamURL = url
        shown = ref
        reloading = false
        backdrop = nil
        outgoing.isMuted = true
        player.isMuted = wantsMuted
        player.currentItem?.preferredPeakBitRate = peak(wantsQuality, rewritten: liveLoaders[active] != nil)
        updatePlaying()
        updateCaptions()
        Task {
            try? await Task.sleep(for: .seconds(0.45))
            // A newer load already owns that player, and has cleared it.
            guard id == loadID else { return }
            empty(outgoingIndex)
            settleLayers()
        }
    }
}

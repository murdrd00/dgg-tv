import SwiftUI
import AVKit
import DGGKit
#if DEBUG
import notify
#endif

extension Color {
    init?(hex: String?) {
        guard var h = hex?.trimmingCharacters(in: .whitespaces), !h.isEmpty else { return nil }
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

#if DEBUG
/// Simulator-only stand-ins for remote buttons that can't be injected there:
/// `xcrun simctl spawn <udid> notifyutil -p com.murdrd.dggtv.debug.menu`
/// Each runs the same action as the real button, so focus transitions can be
/// exercised without hardware. Compiled out of Release.
enum DebugRemote {
    static let menu = Notification.Name("debug.menu")
    static let playPause = Notification.Name("debug.playpause")
    static let select = Notification.Name("debug.select")
    static let up = Notification.Name("debug.up")
    private static var tokens: [Int32] = []

    static func install() {
        guard tokens.isEmpty else { return }
        for (darwin, name) in [("com.murdrd.dggtv.debug.menu", menu),
                               ("com.murdrd.dggtv.debug.playpause", playPause),
                               ("com.murdrd.dggtv.debug.select", select),
                               ("com.murdrd.dggtv.debug.up", up)] {
            var t: Int32 = 0
            notify_register_dispatch(darwin, &t, .main) { _ in
                NotificationCenter.default.post(name: name, object: nil)
            }
            tokens.append(t)
        }
    }
}
#endif

/// Apple's blur, held part-way. A blur effect can't be given a strength, but
/// animating one in and pausing partway leaves it at that fraction. The other
/// routes failed: the full effect is far too strong, and SwiftUI's `.blur` on a
/// video layer left it black more often than not.
struct LightBlur: UIViewRepresentable {
    /// Strengths from 0 to 1, one for backdrops and one for what sits on them.
    static let backdrop: CGFloat = 0.1
    static let panel: CGFloat = 0.2

    var amount = LightBlur.backdrop
    var cornerRadius: CGFloat = 0

    final class Host: UIVisualEffectView {
        var amount: CGFloat = 0
        var radius: CGFloat = 0 { didSet { setNeedsLayout() } }
        private var animator: UIViewPropertyAnimator?
        private var observer: NSObjectProtocol?

        init() {
            super.init(effect: nil)
            layer.cornerCurve = .continuous
            clipsToBounds = true
            // The system ends paused animators in the background.
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart() }
            }
        }

        required init?(coder: NSCoder) { fatalError("not supported") }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = min(radius, bounds.height / 2)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { restart() }
        }

        private func restart() {
            animator?.stopAnimation(true)
            effect = nil
            let a = UIViewPropertyAnimator(duration: 1, curve: .linear) { [weak self] in
                self?.effect = UIBlurEffect(style: .regular)
            }
            a.pausesOnCompletion = true
            a.fractionComplete = amount
            animator = a
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            animator?.stopAnimation(true)
        }
    }

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.amount = amount
        v.radius = cornerRadius
        return v
    }

    func updateUIView(_ v: Host, context: Context) { v.radius = cornerRadius }
}

extension EnvironmentValues {
    /// Pinned chat on pure black: cards drop their grey fill for an outline.
    @Entry var oledCards = false
    /// The app's colours; see `ChatTheme`.
    @Entry var appTheme = ChatTheme.site
}

extension View {
    /// The card behind a pin or poll. It reaches past its content on each side,
    /// so what's inside keeps the same margins as the chat around it.
    func chatCard(focused: Bool = false) -> some View {
        modifier(ChatCard(focused: focused))
    }

    /// The app's one panel surface. Not Liquid Glass: over moving video, two
    /// panels of that held a 2nd-generation Apple TV 4K to about 10fps, where
    /// this blur is close to free.
    ///
    /// Anything clipping this must clip the content first, then call this:
    /// a mask above a blur view can stop it blurring.
    func glassPanel(cornerRadius: CGFloat, shown: Bool = true) -> some View {
        modifier(GlassPanel(cornerRadius: cornerRadius, shown: shown))
    }
}

/// A theme tints the glass with its page colour and edges it in its accent.
private struct GlassPanel: ViewModifier {
    var cornerRadius: CGFloat
    var shown: Bool
    @Environment(\.appTheme) private var theme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content.background {
            ZStack {
                LightBlur(amount: LightBlur.panel, cornerRadius: cornerRadius)
                if let page = theme.background {
                    // Dark words need more of a light page under them to read over video.
                    shape.fill(Color(page).opacity(theme.light ? 0.82 : 0.55))
                    shape.strokeBorder(Color(theme.link).opacity(0.28), lineWidth: 1.5)
                } else {
                    shape.fill(.black.opacity(0.3))
                    shape.strokeBorder(.white.opacity(0.16), lineWidth: 1.5)
                }
            }
            .opacity(shown ? 1 : 0)
        }
    }
}

struct BigscreenView: View {
    @State private var vm = BigscreenViewModel()
    @State private var emotes = EmoteImageStore()
    @State private var lineCache = LineCache()
    @AppStorage("chatVisible") private var chatVisible = true
    // The embed bar is a switching aid, not a permanent overlay: show it when
    // you change embeds, then get it out of the way.
    @State private var barVisible = true
    private var barNeverHides: Bool {
        vm.barAutoHideSeconds >= BigscreenViewModel.barNeverHides
    }
    @State private var hideBar: Task<Void, Never>?
    @State private var lastPoke = Date.distantPast
    @State private var showSettings = false
    /// The blur outlasts a thumbnail's fade, or it would go sharp on its way out.
    @State private var thumbnailFading = false
    @State private var youTubeFailed = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var previewTask: Task<Void, Never>?
    /// The app opens on the embed list; Menu from the player returns to it.
    @State private var watching = false
    /// The first moments after launch, with only the background up. Opened from
    /// Top Shelf, the link arrives just after the first frame, and without this
    /// the list and chat showed for a moment before the stream took over.
    @State private var booting = true
    @Namespace private var barNS

    // Chat scrolling
    @State private var autoscroll = true
    /// The line at the bottom of the rail while scrolled back. A line rather
    /// than an index, because trimming old lines shifts every index.
    @State private var scrollTarget: UUID?
    @State private var scrollBase: Int?
    @State private var lastSwipeEnd = Date.distantPast
    @State private var resumeAutoscroll: Task<Void, Never>?

    private let lineDistance: CGFloat = 60
    /// How far across the remote a swipe has to go to change embeds.
    private let sidewaysToSwitch: CGFloat = 380
    @State private var sidewaysBase: CGFloat = 0
    @State private var lastSidewaysEnd = Date.distantPast
    /// -1 to 1: how close a swipe is to switching, and which way.
    @State private var barStretch: CGFloat = 0
    /// A thumb held on the remote keeps chat paused by itself, so letting go
    /// only needs long enough to lift it and start another swipe.
    private let afterSwipeHold: Duration = .seconds(2)
    private let rank  = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    private let liveness = Timer.publish(every: 25, on: .main, in: .common).autoconnect()
    private let flush = Timer.publish(every: 0.12, on: .main, in: .common).autoconnect()
    /// New emotes and flairs go live on the site whenever, and the app can sit
    /// open for days.
    private let catalogs = Timer.publish(every: 600, on: .main, in: .common).autoconnect()

    /// One continuous screen, not two. The picture and chat stay alive and in
    /// place, and only the blur and the list change, so going in and out of a
    /// stream never cuts or reloads.
    var body: some View {
        ZStack {
            stage
            chatLayer
            // Under a wide picture it sits at the strip's right instead.
            if !chatShown { FloatingPoll(vm: vm) }
            if watching {
                playerControls
                    .transition(.opacity)
                if let offer = vm.hostOffer {
                    hostOfferCard(offer)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            } else if !booting {
                HomeView(vm: vm, store: emotes,
                         onSettings: { showSettings = true },
                         onHighlight: highlight,
                         onChatPan: handlePan) { ref in
                    previewTask?.cancel()
                    vm.select(ref)
                    withAnimation(Self.screenChange) { watching = true }
                }
                .transition(.opacity.combined(with: .offset(x: vm.chatSide == .right ? -50 : 50)))
            }
        }
        // A stream holds off the screensaver; Home and an ended stream don't.
        .onChange(of: watching && vm.isPlaying, initial: true) { _, keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        // What's on screen changed: follow it if its shape is already known.
        .onChange(of: vm.top) { _, top in
            if barSettled[top] { heldShape = barShapes[top] }
        }
        // Back on Home: the next stream starts from nothing held over.
        .onChange(of: watching) { _, on in if !on { heldShape = nil } }
        .onChange(of: vm.backdrop) { old, new in
            guard old != nil, new == nil else { return }
            thumbnailFading = true
            Task {
                try? await Task.sleep(for: .seconds(0.4))
                thumbnailFading = false
            }
        }
        .onChange(of: vm.barAutoHideSeconds) { _, _ in pokeBar() }
        .onChange(of: vm.previewOnHome) { _, on in
            if !on && !watching { vm.stopPlayback() }
        }
        // Covers leaving for the YouTube app too, or the audio would carry on.
        .onChange(of: vm.awayStreamGone) { _, _ in
            guard watching else { return }
            leavePlayer()
            vm.stopPlayback()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: vm.suspend()
            case .active:
                vm.foregrounded()
                vm.resume()
                refreshCatalogs()
            default:          break
            }
        }
        .onReceive(catalogs) { _ in refreshCatalogs() }
        // The timer starts over once the new stream is up, so the bar doesn't
        // vanish the moment it arrives.
        .onChange(of: vm.switching) { _, now in if !now, watching { pokeBar() } }
        // From Top Shelf: straight into that stream.
        .onOpenURL { url in
            guard url.scheme == "dggtv",
                  let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "ref" })?.value,
                  let ref = EmbedRef.scan(token).first else { return }
            previewTask?.cancel()
            // At launch there's no Home on screen to animate away from.
            let animation = booting ? nil : Self.screenChange
            vm.isWatching = true
            vm.select(ref)
            withAnimation(animation) {
                watching = true
                booting = false
            }
        }
        .task {
            try? await Task.sleep(for: Self.bootHold)
            withAnimation(.easeOut(duration: 0.3)) { booting = false }
        }
        // Followed a host: show where it went.
        .onChange(of: vm.followedHost) { _, _ in if watching { pokeBar() } }
        .onPlayPauseCommand { showSettings = true }
        // An overlay inside this same focusable ZStack never received focus —
        // nothing highlighted and Select did nothing. A modal presentation has
        // its own focus environment, so the controls are reachable.
        .fullScreenCover(isPresented: $showSettings) {
            SettingsView(vm: vm, emotes: emotes, chatVisible: $chatVisible, onWatch: { ref in
                showSettings = false
                previewTask?.cancel()
                vm.isWatching = true
                vm.select(ref)
                withAnimation(Self.screenChange) { watching = true }
            }) {
                showSettings = false
            }
            .onExitCommand { showSettings = false }
        }
        .environment(\.appTheme, vm.chatTheme)
        // A light theme turns the system's own controls light too. Default
        // leaves the TV's setting alone.
        .preferredColorScheme(vm.chatTheme == .site ? nil : vm.chatTheme.light ? .light : .dark)
        // Default is the app as it always was, with the system's own colours.
        .tint(vm.chatTheme == .site ? nil : Color(vm.chatTheme.link))
        #if DEBUG
        .onAppear { DebugRemote.install() }
        .onReceive(NotificationCenter.default.publisher(for: DebugRemote.menu)) { _ in
            if showSettings { showSettings = false }
            else if watching { leavePlayer() }
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugRemote.playPause)) { _ in
            showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugRemote.select)) { _ in
            if watching, !showSettings { selectPressed() }
        }
        .onReceive(NotificationCenter.default.publisher(for: DebugRemote.up)) { _ in
            if watching, !showSettings { upPressed() }
        }
        #endif
        .onReceive(rank)  { _ in vm.tick() }
        .onReceive(liveness) { _ in vm.refreshLiveness() }
        .onChange(of: watching, initial: true) { _, now in vm.isWatching = now }
        .onChange(of: chatShown, initial: true) { _, shown in vm.chatHidden = !shown }
        .onChange(of: watching) { _, now in
            // Returning to the list re-checks it; entering a stream shows the
            // bar, which may have auto-hidden long before anything was picked.
            youTubeFailed = false
            if now { pokeBar() } else { vm.refreshNow() }
        }
        // Scrolled back, new lines wait so what you're reading holds still.
        .onReceive(flush) { _ in if autoscroll { vm.flush() } }
        // Hiding the pin is done with what's above chat: back to live.
        .onChange(of: vm.pinIsHidden) { _, hidden in if hidden, !autoscroll { followLiveChat() } }
        .task {
            // Dev hook: the simulator can't send play/pause, so allow opening
            // Settings directly to check focus behaviour.
            if ProcessInfo.processInfo.environment["DGGTV_OPEN_SETTINGS"] != nil {
                showSettings = true
            }
            pokeBar()
            vm.start()
            vm.refreshLiveness()
            #if DEBUG
            // Dev hook: straight into a stream, as a Top Shelf link would.
            if let token = ProcessInfo.processInfo.environment["DGGTV_WATCH"],
               let ref = EmbedRef.scan(token).first {
                vm.isWatching = true
                vm.select(ref)
                watching = true
                booting = false
            }
            if let text = ProcessInfo.processInfo.environment["DGGTV_TEST_BROADCAST"] {
                vm.runFakeBroadcast(text)
            }
            if let token = ProcessInfo.processInfo.environment["DGGTV_TEST_PRIMETIME"],
               let host = EmbedRef.scan(token).first {
                vm.runFakePrimetime(host)
            }
            if let text = ProcessInfo.processInfo.environment["DGGTV_TEST_PIN"] {
                Task {
                    try? await Task.sleep(for: .seconds(6))
                    vm.runFakePin(text)
                }
            }
            if let kind = ProcessInfo.processInfo.environment["DGGTV_TEST_POLL"] {
                Task {
                    let at = ProcessInfo.processInfo.environment["DGGTV_TEST_POLL_AT"].flatMap(Double.init) ?? 8
                    try? await Task.sleep(for: .seconds(at))
                    vm.runFakePoll(hidden: kind == "hidden")
                }
            }
            #endif
            await emotes.load()
            vm.emotePrefixes = emotes.allPrefixes
            #if DEBUG
            vm.stageChat()
            #endif
            // Dev hook: "nick:message|nick#flair:message", to try specific emotes.
            if let lines = ProcessInfo.processInfo.environment["DGGTV_TEST_LINES"] {
                // Repeats so they're still on screen in a fast-moving chat.
                for _ in 0..<(ProcessInfo.processInfo.environment["DGGTV_TEST_REPEAT"].flatMap(Int.init) ?? 1) {
                    for line in lines.split(separator: "|") {
                        let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                        guard parts.count == 2 else { continue }
                        let who = parts[0].split(separator: "#").map(String.init)
                        vm.injectTestLine(parts[1], nick: who[0], features: Array(who.dropFirst()))
                    }
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
        }
        .onDisappear { vm.stop() }
    }

    private static let screenChange = Animation.smooth(duration: 0.45)
    /// How long launch waits for a link before showing Home.
    private static let bootHold: Duration = .milliseconds(350)

    /// How far overlay chat sits from the screen edges: the tvOS safe area.
    private static let chatInset = EdgeInsets(top: 60, leading: 80, bottom: 60, trailing: 80)

    /// Chat beside the picture rather than over it.
    private var pinned: Bool { watching && vm.chatMode == .pinned && chatVisible }
    private var chatShown: Bool { watching ? chatVisible : !booting }
    /// Something to look at behind the list, so the gradient can rest.
    private var hasPicture: Bool {
        vm.streamURL != nil || vm.backdrop != nil || vm.isStaged
    }
    /// Follows what's on screen, not what's selected: a thumbnail stays up, and
    /// stays blurred, while the stream replacing it loads.
    private var pictureIsBackdrop: Bool {
        hasPicture && (!watching || vm.backdrop != nil || thumbnailFading)
    }

    /// Everything behind the controls, always in the same place.
    private var stage: some View {
        ZStack {
            HomeBackdrop(paused: hasPicture || showSettings)
            Color.black.ignoresSafeArea().opacity(watching ? 1 : 0)

            ForEach(vm.players.indices, id: \.self) { i in
                // Only beside pinned chat, where bars inside the stream sit
                // inside the space chat already took.
                ZStack {
                    LivePlayerView(player: vm.players[i], cropsBars: vm.cropsBars && watching && pinned,
                                   onCrop: { crop, shape, settled in noteCrop(i, crop, shape, settled) }) { ready in
                        vm.setDisplayReady(ready, player: i)
                    }
                    // AV1 on a TV without the hardware for it; see `AV1Player`.
                    AV1VideoView(player: vm.av1Players[i], cropsBars: vm.cropsBars && watching && pinned,
                                  onCrop: { crop, shape, settled in noteCrop(i, crop, shape, settled) })
                }
                .padding(vm.chatSide == .right ? .trailing : .leading,
                         pinned ? sideChat : 0)
                .padding(.bottom, chatBelow ?? 0)
                .ignoresSafeArea()
                .opacity(vm.fadingOut == i ? 0 : 1)
                .zIndex(i == vm.top ? 1 : 0)
            }
            .ignoresSafeArea()
            .zIndex(1)

            #if DEBUG
            if let poster = vm.stagePoster {
                Image(uiImage: poster)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(vm.chatSide == .right ? .trailing : .leading,
                             pinned ? sideChat : 0)
                    .ignoresSafeArea()
                    .zIndex(1.2)
            }
            #endif

            // Holds the picture still across a skip and dissolves into the new one.
            if let frame = vm.skipFrame {
                Image(uiImage: Self.cropped(frame, to: barCrops[vm.top]))
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(vm.chatSide == .right ? .trailing : .leading,
                             pinned ? sideChat : 0)
                    .padding(.bottom, chatBelow ?? 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(1.5)
            }

            if watching, vm.captionsOn {
                CaptionView(captions: vm.captions)
                    .padding(vm.chatSide == .right ? .trailing : .leading,
                             pinned ? sideChat : 0)
                    .padding(.bottom, chatBelow ?? 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .zIndex(1.6)
            }

            // Over the video, so it can fade in before the video goes.
            if let image = vm.backdrop {
                Color.clear
                    .overlay {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                    .clipped()
                    .ignoresSafeArea()
                    .id(image)
                    .transition(.opacity)
                    .zIndex(2)
            }

            // The same treatment wherever a picture is a backdrop.
            // The blur snaps rather than fades: it's too light for that to
            // show, and fading a full-screen blur costs frames on older TVs.
            LightBlur()
                .ignoresSafeArea()
                .opacity(pictureIsBackdrop ? 1 : 0)
                .transaction { $0.animation = nil }
                .zIndex(3)
            Color.black.opacity(pictureIsBackdrop ? 0.15 : 0)
                .ignoresSafeArea()
                .zIndex(3)
        }
        .animation(.easeInOut(duration: 0.4), value: vm.fadingOut)
        .animation(Self.screenChange, value: watching)
        .animation(.easeInOut(duration: 0.35), value: vm.streamURL)
        .animation(.easeInOut(duration: 0.35), value: vm.backdrop)
    }

    /// One chat view in every mode. It changes shape rather than being swapped
    /// out, so it never rebuilds or loses its place.
    private var chatLayer: some View {
        HStack(spacing: 0) {
            if vm.chatSide == .right || chatBelow != nil { Spacer(minLength: 0) }
            chatRail
                .frame(width: chatBelow == nil ? chatWidth : nil)
                .frame(maxWidth: chatBelow == nil ? nil : .infinity,
                       maxHeight: .infinity, alignment: .bottom)
                .frame(height: chatBelow)
                .background((vm.oledChat ? Color.black : vm.chatTheme.background.map { Color($0) } ?? Color(white: 0.07))
                    .opacity(pinned ? 1 : 0))
                .environment(\.oledCards, pinned && vm.oledChat)
                // Inline emote images would otherwise escape the rail and draw
                // over the video at the same y as their line.
                .clipShape(.rect(cornerRadius: pinned ? 0 : 28))
                .glassPanel(cornerRadius: Self.panelRadius, shown: !pinned)
            if vm.chatSide == .left, chatBelow == nil { Spacer(minLength: 0) }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(pinned ? EdgeInsets() : Self.chatInset)
        .ignoresSafeArea()
        .opacity(chatShown ? 1 : 0)
        .allowsHitTesting(false)
    }

    /// Everything that only makes sense while watching lives here, including
    /// the remote handlers. On a shared root they fired from Home too, and even
    /// with a guard the root's exit handler swallowed Menu, so the app could
    /// never be backed out of from its first screen.
    private var playerControls: some View {
        ZStack {
            if !vm.isStaged, vm.streamURL == nil || vm.selected?.youTubeAppURL != nil { placeholder }

            // Embed switcher — leading-aligned, clipped rather than overflowing.
            VStack {
                HStack(spacing: 0) {
                    if vm.chatSide == .left && chatVisible {
                        Spacer().frame(width: sideChat)
                    }
                    embedBar
                        .clipShape(.capsule)
                        .glassPanel(cornerRadius: 999)
                        .frame(maxWidth: barRoom, alignment: .leading)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            // Stays mounted even when hidden: if the pills leave the view
            // hierarchy, focus has nowhere to return to and the remote looks
            // dead.
            .opacity(barShown ? 1 : 0)
            .offset(y: barShown ? 0 : -60)
            .allowsHitTesting(barShown)
            .animation(.snappy(duration: 0.3), value: barShown)

            if badgeInRow {
                let shown = vm.latencyCounter == .on || barShown
                LatencyBadge(player: vm.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    // In the corner of the picture, not behind chat.
                    .padding(.trailing, chatVisible && vm.chatSide == .right
                             ? sideChat + 16 : 0)
                    // Auto-hide leaves exactly as the bar does, so the two
                    // read as one row.
                    .opacity(shown ? 1 : 0)
                    .offset(y: shown ? 0 : -60)
                    .animation(.snappy(duration: 0.3), value: shown)
                    .allowsHitTesting(false)
            }
        }
        // Unmounted under Settings: its recognisers sit on the window, and a
        // vertical pan there would take the swipes that move between rows.
        .background {
            if !showSettings {
                RemoteTouchSurface(onPan: handlePan, onSideways: handleSideways,
                                   onSelect: selectPressed,
                                   onUp: upPressed,
                                   onTouch: { pokeBar() })
            }
        }
        .focusable()
        .onMoveCommand { dir in
            switch dir {
            case .left:
                clickSideways(-1)
            case .right:
                clickSideways(1)
            case .up:
                clickVertical(-1)
            case .down:
                clickVertical(1)
            @unknown default: break
            }
        }
        .onExitCommand { leavePlayer() }
        .onChange(of: vm.selected) { _, _ in youTubeFailed = false }
    }

    /// Menu from the player: the stream carries on, muted, behind the list.
    private func refreshCatalogs() {
        Task {
            if await emotes.refresh() { vm.emotePrefixes = emotes.allPrefixes }
            await vm.refreshFlairs()
        }
    }

    private func leavePlayer() {
        vm.clearRailFocus()
        followLiveChat()
        vm.leavePlayer()
        withAnimation(Self.screenChange) { watching = false }
    }

    /// A row got focus on Home. The wait means sweeping past rows loads none of
    /// them. Left alone for long, the preview stops so a forgotten TV isn't
    /// streaming all night.
    private func highlight(_ ref: EmbedRef) {
        previewTask?.cancel()
        guard vm.previewOnHome else { return }
        previewTask = Task {
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled else { return }
            if ref.playsInApp || ref.youTubeAppURL != nil { vm.preview(ref) }
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled, !watching else { return }
            vm.stopPlayback()
        }
    }

    /// Vertical drag scrolls chat. Horizontal is deliberately NOT handled:
    /// moving between embeds is focus movement, so tvOS provides the swipe
    /// feel (resistance, settle, commit) rather than us guessing thresholds.
    private func handlePan(_ t: CGPoint, _ phase: RemoteTouchSurface.Phase) {
        guard chatShown else { return }
        let items = vm.items
        switch phase {
        case .began:
            scrollBase = chatIndex(in: items)
            resumeAutoscroll?.cancel()
        case .changed:
            guard let base = scrollBase else { return }
            let target = base - Int(t.y / lineDistance)
            // Chat only pauses once it has really moved. A thumb resting on the
            // remote also starts a pan, and pausing for that left up scrolling
            // chat instead of reaching the pin.
            guard !autoscroll || target != base else { return }
            autoscroll = false
            scrollChat(to: target, in: items)
        case .ended:
            scrollBase = nil
            guard !autoscroll else { return }
            lastSwipeEnd = Date()
            settleChat(hold: afterSwipeHold)
        }
    }

    private func clickSideways(_ direction: Int) {
        // A swipe can arrive as a move command too once it ends.
        guard Date().timeIntervalSince(lastSidewaysEnd) > 0.4 else { return }
        pokeBar()
        vm.step(direction)
    }

    /// A swipe across the remote. It shows the bar straight away, then stretches
    /// the selected bubble towards the next one until it's far enough to switch,
    /// so a small swipe only brings the bar up. Clicks don't come through here.
    private func handleSideways(_ t: CGPoint, _ phase: RemoteTouchSurface.Phase) {
        switch phase {
        case .began:
            sidewaysBase = t.x
            pokeBar()
        case .changed:
            // The bar is already up from `.began`. Restarting its timer on every
            // movement was a new task sixty times a second for the whole swipe.
            if Date().timeIntervalSince(lastPoke) > 0.25 { pokeBar() }
            let travel = t.x - sidewaysBase
            guard abs(travel) >= sidewaysToSwitch else {
                barStretch = travel / sidewaysToSwitch
                return
            }
            sidewaysBase = t.x
            barStretch = 0
            vm.step(travel > 0 ? 1 : -1)
        case .ended:
            lastSidewaysEnd = Date()
            pokeBar()
            withAnimation(.snappy(duration: 0.25)) { barStretch = 0 }
        }
    }

    /// Up or down clicked. Clicks pick things, the pin and poll options, and
    /// never scroll chat: that's what swipes are for.
    /// A real click on the top of the remote, which outranks any swipe: chat
    /// stops wherever it was scrolled and the pin is highlighted.
    private func upPressed() {
        guard chatVisible || vm.railHasStops else { pokeBar(); return }
        if !autoscroll { followLiveChat() }
        vm.focusPin()
        upPressedAt = Date()
    }
    /// The same click can arrive again as a move command; that one's dropped.
    @State private var upPressedAt = Date.distantPast

    private func clickVertical(_ direction: Int) {
        if direction < 0, Date().timeIntervalSince(upPressedAt) < 0.5 { return }
        // A swipe can arrive as a move command too once it ends.
        guard Date().timeIntervalSince(lastSwipeEnd) > 0.4 else { return }
        if chatVisible || vm.railHasStops { vm.moveRailFocus(direction) } else { pokeBar() }
    }

    private func chatIndex(in items: [ChatItem]) -> Int {
        items.firstIndex { $0.id == scrollTarget } ?? max(0, items.count - 1)
    }

    private func scrollChat(to index: Int, in items: [ChatItem]) {
        guard !items.isEmpty else { return }
        scrollTarget = items[max(0, min(items.count - 1, index))].id
    }

    /// Back at the newest line, follow live straight away. Otherwise hold the
    /// position, then return once the remote has been left alone.
    private func settleChat(hold: Duration) {
        resumeAutoscroll?.cancel()
        guard scrollTarget != vm.items.last?.id else {
            followLiveChat()
            return
        }
        resumeAutoscroll = Task {
            try? await Task.sleep(for: hold)
            guard !Task.isCancelled else { return }
            followLiveChat()
        }
    }

    private func followLiveChat() {
        resumeAutoscroll?.cancel()
        scrollTarget = nil
        scrollBase = nil
        autoscroll = true
    }

    /// The delay badge shares the top row with the embed bar, and the bar
    /// makes room, instead of the badge dropping below it.
    private var badgeInRow: Bool {
        vm.latencyCounter != .off && vm.selected?.youTubeAppURL == nil
    }
    private static let badgeRoom: CGFloat = 150

    private var barRoom: CGFloat {
        1760 - (chatVisible ? sideChat + 16 : 0) - (badgeInRow ? Self.badgeRoom : 0)
    }

    /// On a YouTube embed Select means the on-screen button. That button is
    /// only drawn, never focusable: a real one would take focus and swallow
    /// Each player's crop past black bars, so a frame held over a skip matches.
    @State private var barCrops: [CGRect?] = [nil, nil]
    @State private var barShapes: [CGFloat?] = [nil, nil]
    @State private var barSettled = [false, false]
    /// The last settled shape of what's on screen. A stream switched to has
    /// none for its first moments, and taking that as "no bars" threw chat
    /// from under a wide film to beside it and back, rebuilding it each way.
    @State private var heldShape: CGFloat?

    private func noteCrop(_ i: Int, _ crop: CGRect?, _ shape: CGFloat?, _ settled: Bool) {
        withAnimation(.easeInOut(duration: 0.6)) {
            barCrops[i] = crop
            barShapes[i] = shape
            barSettled[i] = settled
            if settled, i == vm.top { heldShape = shape }
        }
        if !settled, i == vm.top { dropHeldShapeSoon() }
    }

    /// The held shape is only for the moment a stream takes to be looked at.
    /// If it can't tell for longer (a dark scene, a stalled picture), the
    /// picture is shown whole, so the layout goes back to fitting that rather
    /// than a shape it no longer has.
    @State private var dropHeld: Task<Void, Never>?
    private func dropHeldShapeSoon() {
        dropHeld?.cancel()
        dropHeld = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !barSettled[vm.top] else { return }
            withAnimation(.easeInOut(duration: 0.6)) { heldShape = nil }
        }
    }

    /// The shape the layout follows: the picture on screen once it's known,
    /// and until then the last one that was.
    private var layoutShape: CGFloat? {
        #if DEBUG
        // Dev hook: lays out as if a scope film were on, to test chat under it.
        if let s = ProcessInfo.processInfo.environment["DGGTV_FAKE_SHAPE"].flatMap(Double.init) { return s }
        #endif
        return barSettled[vm.top] ? barShapes[vm.top] : heldShape
    }

    /// Chat's width as drawn. Beside a cropped picture whose shape is close
    /// to the space left, chat gives or takes the difference so the picture
    /// fills it exactly: no bars and nothing trimmed. Otherwise the setting.
    /// Beside pinned chat, a picture about 2:1 or wider (scope films) is small:
    /// it fills the width and chat takes the strip under it instead. Its height,
    /// or nil for chat beside. Follows the crop, which is already steady.
    private var chatBelow: CGFloat? {
        guard pinned, vm.cropsBars, let shape = layoutShape else { return nil }
        let room = Self.screen.height - Self.screen.width / shape
        return room >= 110 ? room : nil
    }
    /// What chat takes from the side: none when it's underneath.
    private var sideChat: CGFloat { chatBelow == nil ? chatWidth : 0 }

    private var chatWidth: CGFloat {
        let set = CGFloat(vm.chatWidth)
        guard pinned, vm.cropsBars, let shape = layoutShape else { return set }
        let fitted = Self.screen.width - shape * Self.screen.height
        return abs(fitted - set) <= 160 && fitted >= 320 ? fitted : set
    }
    private static let screen = CGSize(width: 1920, height: 1080)

    private static func cropped(_ image: UIImage, to crop: CGRect?) -> UIImage {
        guard let crop, let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let rect = CGRect(x: crop.minX * w, y: crop.minY * h, width: crop.width * w, height: crop.height * h).integral
        guard let part = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: part, scale: image.scale, orientation: image.imageOrientation)
    }

    /// left/right, trapping you on this embed.
    private func selectPressed() {
        if vm.acceptHostOffer() { return }
        if vm.railSelect() { return }
        if vm.blockedByPrimetime(vm.selected), let host = vm.hostedRef, host.playsInApp {
            vm.select(host)
            pokeBar()
            return
        }
        if vm.playerError != nil {
            vm.retryStream()
        } else if let url = vm.selected?.youTubeAppURL {
            openURL(url) { opened in youTubeFailed = !opened }
        } else if vm.switching {
            pokeBar()
        } else {
            // Reload, which the bar shows as loading. Touching the trackpad
            // still brings the bar up on its own.
            vm.reloadStream()
            pokeBar()
        }
    }

    /// While a switch is loading, the bar stays to say so, whatever its timer.
    private var barShown: Bool { barVisible || (watching && vm.switching) }

    /// Reveal the embed bar, then fade it after a few idle seconds.
    private func pokeBar() {
        lastPoke = Date()
        hideBar?.cancel()
        barVisible = true
        guard !barNeverHides else { return }
        hideBar = Task {
            try? await Task.sleep(for: .seconds(vm.barAutoHideSeconds))
            guard !Task.isCancelled else { return }
            barVisible = false
        }
    }

    /// With Follow hosts on Ask: a card at the bottom for a few seconds.
    private func hostOfferCard(_ offer: BigscreenViewModel.HostOffer) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 18) {
                PlatformIcon(platform: offer.ref.platform)
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(offer.isDestiny ? "\(vm.name(for: offer.ref)) is live"
                                         : "Now hosting \(vm.name(for: offer.ref))")
                        .font(.headline)
                    Text("Select to watch").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 30).padding(.vertical, 20)
            .glassPanel(cornerRadius: 999)
            .padding(.bottom, 60)
        }
        .padding(vm.chatSide == .right ? .trailing : .leading,
                 chatVisible ? sideChat : 0)
        .padding(.bottom, chatBelow ?? 0)
        .animation(.snappy, value: vm.hostOffer)
        .allowsHitTesting(false)
    }

    /// A stream that's offline or won't connect: who it is, what's wrong, and
    /// that it's being looked after, rather than a warning sign.
    /// As the site shows it: the streamer crossed out, and what's allowed.
    private func primetimeCard(_ ref: EmbedRef) -> some View {
        VStack(spacing: 26) {
            Group {
                if let avatar = vm.avatars[ref.token] {
                    Image(uiImage: avatar).resizable().scaledToFill().saturation(0.4)
                } else {
                    ZStack {
                        Color.white.opacity(0.1)
                        PlatformIcon(platform: ref.platform)
                            .frame(width: 64, height: 64)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .frame(width: 168, height: 168)
            .clipShape(.circle)
            .overlay {
                Image(systemName: "nosign")
                    .resizable()
                    .fontWeight(.semibold)
                    .foregroundStyle(Self.primetimePink)
                    .frame(width: 200, height: 200)
            }
            .frame(width: 200, height: 200)
            .animation(.easeOut(duration: 0.3), value: vm.avatars[ref.token] != nil)

            VStack(spacing: 10) {
                Text("Primetime mode is on").font(.title2.weight(.semibold))
                Text(vm.hostedRef.map { "Everything but the hosted stream, \(vm.name(for: $0)), is blocked." }
                     ?? "Everything but the hosted stream is blocked.")
                    .font(.title3).foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
            if let host = vm.hostedRef, host.playsInApp {
                Text("Press Select to watch \(vm.name(for: host))")
                    .font(.callout).foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    private static let primetimePink = Color(red: 0.86, green: 0.25, blue: 0.47)

    private func streamDown(_ ref: EmbedRef) -> some View {
        VStack(spacing: 20) {
            Group {
                if let avatar = vm.avatars[ref.token] {
                    Image(uiImage: avatar).resizable().scaledToFill()
                        .transition(.opacity)
                } else {
                    ZStack {
                        Color.white.opacity(0.1)
                        PlatformIcon(platform: ref.platform)
                            .frame(width: 64, height: 64)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .frame(width: 168, height: 168)
            .clipShape(.circle)
            .overlay(Circle().strokeBorder(.white.opacity(0.15), lineWidth: 2))
            // Offline reads as asleep, not broken.
            .saturation(vm.errorIsOffline ? 0.2 : 1)
            .animation(.easeOut(duration: 0.3), value: vm.avatars[ref.token] != nil)

            VStack(spacing: 8) {
                Text(vm.name(for: ref)).font(.title2.weight(.semibold))
                Text(vm.errorIsUnplayable ? "Can't play in this app"
                     : vm.errorIsAV1 ? "Can't play this format"
                     : vm.errorIsOffline ? "Offline" : "Couldn't connect")
                    .font(.title3).foregroundStyle(.white.opacity(0.7))
            }
            // A range that ends before it starts is a crash, and the time can
            // pass between being set and being drawn.
            if let at = vm.retryAt, let wait = Self.countdown(to: at) {
                (Text("Checking again in ") + Text(timerInterval: wait, countsDown: true))
                    .font(.callout).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.45))
            }
            Text(vm.errorIsUnplayable ? "\(ref.platform.rawValue.capitalized) only plays in a browser · Swipe for another embed"
                 : vm.errorIsAV1 ? "AV1 video needs newer hardware · Swipe for another embed"
                 : "Select to check now · Swipe for another embed")
                .font(.callout).foregroundStyle(.white.opacity(0.45))
        }
        .multilineTextAlignment(.center)
    }

    /// Nil once the moment has passed.
    static func countdown(to end: Date) -> ClosedRange<Date>? {
        let now = Date()
        return end > now ? now...end : nil
    }

    private var placeholder: some View {
        VStack(spacing: 18) {
            if let ref = vm.selected, vm.blockedByPrimetime(ref) {
                primetimeCard(ref)
            } else if let ref = vm.selected, ref.youTubeAppURL != nil {
                Text(vm.name(for: ref)).font(.title2.weight(.semibold))
                    .shadow(color: .black.opacity(0.7), radius: 6)
                Text(youTubeFailed
                     ? "Couldn't open YouTube. Check that the app is installed."
                     : "YouTube streams can't play in this app.")
                    .font(.callout).foregroundStyle(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.7), radius: 6)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    PlatformIcon(platform: .youtube).frame(width: 32, height: 32)
                    Text("Open in YouTube")
                }
                .font(.headline)
                .foregroundStyle(.black)
                .padding(.horizontal, 34).padding(.vertical, 16)
                .background(.white, in: .capsule)
                .padding(.top, 10)
            } else if vm.playerError != nil, let ref = vm.selected {
                streamDown(ref)
            } else if let err = vm.playerError {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 56))
                Text(err).font(.title3).multilineTextAlignment(.center)
                Text("Press Select to try again")
                    .font(.callout).foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView()
                if let ref = vm.selected {
                    Text(vm.name(for: ref))
                        .font(.callout).foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .foregroundStyle(.white)
        // Fill the space so pinned chat stays at the edge with nothing playing.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Overlay chat floats above this, so centre in what's left of the
        // screen or long messages run underneath it.
        .padding(vm.chatSide == .right ? .trailing : .leading,
                 chatVisible && vm.chatMode == .overlay ? chatWidth : 0)
    }

    private var embedBar: some View {
        let all = vm.switchableEmbeds
        let idx = all.firstIndex { $0.ref == vm.selected } ?? 0
        let fit = fittingPills(all, around: idx)

        return HStack(spacing: 14) {
            moreEmbeds(fit.window.lowerBound)
            ForEach(all[fit.window]) { embedPill($0, nameCap: fit.nameCap) }
            moreEmbeds(all.count - fit.window.upperBound)
        }
        .animation(.snappy(duration: 0.28), value: vm.selected)
        // The same on every side, so the highlight's round ends sit concentric
        // with the bar's when it's at either end.
        .padding(Self.barInset)
    }

    private static let barInset: CGFloat = 11

    /// Home's header buttons are 65pt capsules sitting this far from the
    /// panel's top and side, so the panel's corner is this plus their 32.5pt
    /// radius. Chat's panel matches, so the two sit together.
    static let panelInset: CGFloat = 16
    static let panelRadius: CGFloat = panelInset + 32.5

    /// As many pills as fit, spreading out from the selected one so stepping past
    /// the edge slides the list along. Names vary too much for a fixed count, and
    /// anything over would be cut off mid-pill. Whatever room is left then goes to
    /// the names that didn't fit in full.
    private func fittingPills(_ all: [EmbedTracker.Entry],
                              around idx: Int) -> (window: Range<Int>, nameCap: CGFloat) {
        guard all.indices.contains(idx) else { return (0..<min(all.count, 1), Self.nameCap) }
        // The bar's own padding, and a +X at each end.
        let moreRoom: CGFloat = 76
        let room = barRoom - 2 * Self.barInset - 2 * moreRoom
        var lo = idx, hi = idx + 1
        var used = pillWidth(all[idx], selected: true)
        var goRight = true
        var blocked = 0
        while blocked < 2 {
            let next = goRight ? hi : lo - 1
            goRight.toggle()
            guard all.indices.contains(next) else { blocked += 1; continue }
            let width = 14 + pillWidth(all[next], selected: false)
            guard used + width <= room else { blocked += 1; continue }
            used += width
            blocked = 0
            if next >= hi { hi = next + 1 } else { lo = next }
        }

        // An end with nothing past it needs no +X.
        let spare = room - used + (lo == 0 ? moreRoom : 0) + (hi == all.count ? moreRoom : 0)
        let cut = all[lo..<hi].filter {
            $0.ref != vm.selected && nameWidth($0) > Self.nameCap
        }.count
        return (lo..<hi, Self.nameCap + (cut > 0 ? max(0, spare) / CGFloat(cut) : 0))
    }

    /// The most an unselected name gets before spare room is shared out.
    private static let nameCap: CGFloat = 190

    private func nameWidth(_ entry: EmbedTracker.Entry) -> CGFloat {
        (vm.name(for: entry.ref) as NSString)
            .size(withAttributes: [.font: UIFont.systemFont(ofSize: 26)]).width
    }

    /// Matches what `embedPill` draws, with a little to spare.
    private func pillWidth(_ entry: EmbedTracker.Entry, selected: Bool) -> CGFloat {
        let count = (compact(entry.viewers) as NSString)
            .size(withAttributes: [.font: UIFont.systemFont(ofSize: 17)]).width
        let name = nameWidth(entry)
        return 32 + 26 + 7 + (selected ? name : min(name, Self.nameCap)) + 7 + count + 8
    }

    /// How many more are off that end of the bar. List order is by viewers, so
    /// the left means busier and the right means quieter.
    @ViewBuilder
    private func moreEmbeds(_ count: Int) -> some View {
        if count > 0 {
            Text("+\(count)")
                .font(.subheadline).monospacedDigit().foregroundStyle(.tertiary)
                .fixedSize()
        }
    }

    private func embedPill(_ entry: EmbedTracker.Entry, nameCap: CGFloat) -> some View {
        let isOn = entry.ref == vm.selected
        return HStack(spacing: 7) {
            PlatformIcon(platform: entry.ref.platform)
                .frame(width: 26, height: 26)
            Text(vm.name(for: entry.ref))
                .lineLimit(1)
                .truncationMode(.tail)
                // The selected pill is uncapped so the full name shows
                // and the capsule grows to fit it.
                .frame(maxWidth: isOn ? nil : nameCap, alignment: .leading)
                .shimmer(isOn && vm.switching)
            Text(compact(entry.viewers))
                .font(.system(size: 17)).monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if vm.offline.contains(entry.ref.token) {
                Image(systemName: "moon.zzz")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: true, vertical: true)
        // Type stays constant across selection: changing size made the
        // selected name truncate MORE, and reflowed the whole row.
        .font(.system(size: 26))
        .foregroundStyle(isOn ? .white : .secondary)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background {
            if isOn {
                Capsule()
                    .fill(.white.opacity(0.20))
                    .matchedGeometryEffect(id: "embedSelection", in: barNS)
                    // Reaches towards the next bubble as a swipe goes.
                    .padding(barStretch > 0 ? .trailing : .leading, -abs(barStretch) * 70)
            }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
    }

    private func compact(_ n: Int) -> String {
        n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }

    /// Its own view so that new chat lines redraw chat alone. As part of this
    /// view, every flush rebuilt the whole screen, Home list included.
    private var chatRail: some View {
        ChatRailView(vm: vm, emotes: emotes, lineCache: lineCache,
                     autoscroll: autoscroll, scrollTarget: scrollTarget,
                     chatWidth: chatBelow == nil ? chatWidth : Self.screen.width,
                     compact: chatBelow != nil, flush: pinned)
    }
}

/// A post on X at the top of chat while it's up, as the site shows when
/// Destiny posts: who, the post itself, and a bar running down to when it goes.
struct XPostCard: View {
    let post: XPost
    let size: CGFloat
    @State private var shownAt = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("@\(post.handle) posted on X")
                .font(.system(size: size * 0.75, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(post.text)
                .font(.system(size: size))
                .fixedSize(horizontal: false, vertical: true)
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let total = max(1, post.expires.timeIntervalSince(shownAt))
                let share = min(max(post.expires.timeIntervalSince(context.date) / total, 0), 1)
                GeometryReader { box in
                    Capsule().fill(.white.opacity(0.5))
                        .frame(width: box.size.width * share)
                }
            }
            .frame(height: 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatCard()
        .transition(.opacity)
        .id(post.id)
    }
}

/// A poll at the top of chat. Its own view, so votes pouring in redraw this and
/// not the chat beneath it.
struct PollCard: View {
    var vm: BigscreenViewModel
    /// For the short strip under a wide film: options side by side and the
    /// hint up in the top line, so it fits the strip's height.
    var wide = false

    /// Every option is shown, whole: cut-off questions and answers left you
    /// guessing. This many or more gets a note of how many there are.
    private static let shown = 4

    var body: some View {
        if let poll = vm.poll {
            VStack(alignment: .leading, spacing: wide ? 8 : 10) {
                header(poll)
                Text(poll.question)
                    .font(.system(size: vm.chatFontSize, weight: .semibold))
                    .lineLimit(wide ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                if wide {
                    let columns = poll.options.count > 4 ? 3 : 2
                    Grid(horizontalSpacing: 8, verticalSpacing: 6) {
                        ForEach(Array(stride(from: 0, to: poll.options.count, by: columns)), id: \.self) { start in
                            GridRow {
                                ForEach(start..<min(start + columns, poll.options.count), id: \.self) { row($0, poll) }
                            }
                        }
                    }
                } else {
                    ForEach(poll.options.indices, id: \.self) { row($0, poll) }
                }
                if !wide, let hint = hint(poll) {
                    Text(hint)
                        .font(.system(size: vm.chatFontSize * 0.75))
                        .foregroundStyle(.secondary)
                }
                if !poll.ended { timeLeft(poll) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .chatCard()
            .transition(.opacity)
        }
    }

    /// Starts full and runs out towards the left, like a battery.
    private func timeLeft(_ poll: ChatPoll) -> some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let left = poll.ends.timeIntervalSince(context.date)
            let share = poll.length > 0 ? min(max(left / poll.length, 0), 1) : 0
            GeometryReader { box in
                Capsule()
                    .fill(Color(hex: "#0079bf") ?? .blue)
                    .frame(width: box.size.width * share)
            }
        }
        .frame(height: 5)
    }

    private func header(_ poll: ChatPoll) -> some View {
        HStack(spacing: 0) {
            Text(poll.weighted ? "Sub-weighted poll" : poll.hidden ? "Hidden poll" : "Poll")
            // Counts up as votes come in, so a share reads as a number of
            // people, and stays put once it ends.
            Text(" · \(poll.votes.formatted()) vote\(poll.votes == 1 ? "" : "s")")
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(poll.votes)))
                .animation(.snappy, value: poll.votes)
            if wide, let hint = hint(poll) { Text(" · " + hint).lineLimit(1) }
            Spacer(minLength: 0)
            if poll.ended {
                Text("Ended")
            } else if let left = BigscreenView.countdown(to: poll.ends) {
                Text(timerInterval: left, countsDown: true)
                    .monospacedDigit()
            }
        }
        .font(.system(size: vm.chatFontSize * 0.75, weight: .medium))
        .foregroundStyle(.secondary)
    }

    /// Only while the remote is working chat.
    private var highlighted: Int? { vm.railActive ? vm.pollFocus : nil }

    private func winner(_ poll: ChatPoll) -> Int? {
        guard poll.ended, !poll.hidden, let top = poll.totals.max(), top > 0 else { return nil }
        return poll.totals.firstIndex(of: top)
    }

    private func row(_ i: Int, _ poll: ChatPoll) -> some View {
        let focused = highlighted == i
        let share = poll.votes > 0 ? Double(poll.totals[i]) / Double(poll.votes) : 0
        let mine = poll.myVote == i + 1 || vm.sentVote == i + 1
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if mine { Image(systemName: "checkmark") }
            Text(poll.options[i]).lineLimit(wide ? 1 : nil).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !poll.hidden {
                Text("\(Int((share * 100).rounded()))%").monospacedDigit()
            }
        }
        .font(.system(size: vm.chatFontSize * 0.9, weight: winner(poll) == i ? .bold : .regular))
        .foregroundStyle(focused ? .black : .primary)
        .padding(.horizontal, 12)
        .padding(.vertical, wide ? 5 : 7)
        .background {
            GeometryReader { box in
                ZStack(alignment: .leading) {
                    if focused { Color.white } else { Color.primary.opacity(0.08) }
                    if !poll.hidden, !focused {
                        Color.primary.opacity(0.22)
                            .frame(width: box.size.width * share)
                    }
                }
            }
        }
        .clipShape(.rect(cornerRadius: 10))
        .animation(.easeOut(duration: 0.2), value: share)
    }

    /// What to do next. The vote count is in the top line, so nothing once
    /// there's nothing left to do.
    private func hint(_ poll: ChatPoll) -> String? {
        let more = poll.options.count > Self.shown ? " · \(poll.options.count) options" : ""
        if poll.ended { return nil }
        if vm.sentVote != nil { return "Sending vote…" }
        if poll.myVote > 0 { return "You voted" + more }
        if !poll.canVote { return vm.accountName == nil ? "Sign in to vote" : nil }
        if !vm.railActive {
            return "Click \(vm.chatSide == .right ? "right" : "left") to vote" + more
        }
        return (vm.pollFocus == nil ? "Click up or down to choose" : "Select to vote") + more
    }
}

/// A poll with chat hidden, on the side chat would be on. Below the top row, so
/// it stays clear of the embed bar and the delay counter.
struct FloatingPoll: View {
    var vm: BigscreenViewModel

    var body: some View {
        ZStack {
            if vm.poll != nil {
                PollCard(vm: vm)
                    .padding(26)
                    .padding(.bottom, -12)
                    .frame(width: vm.chatWidth)
                    .glassPanel(cornerRadius: 28)
                    .transition(.opacity.combined(
                        with: .offset(x: vm.chatSide == .right ? 40 : -40)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: vm.chatSide == .right ? .topTrailing : .topLeading)
        .padding(EdgeInsets(top: 144, leading: 80, bottom: 60, trailing: 80))
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.smooth(duration: 0.3), value: vm.poll != nil)
    }
}

private struct ChatCard: ViewModifier {
    var focused: Bool
    @Environment(\.oledCards) private var oled
    @Environment(\.appTheme) private var theme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let fill: Color = focused ? .primary.opacity(0.2) : oled ? .clear
            : theme.raised.map { Color($0).opacity(0.85) } ?? .white.opacity(0.1)
        return content
            .padding(12)
            .background(fill, in: shape)
            .overlay {
                if focused { shape.strokeBorder(.primary, lineWidth: 3) }
                else if oled { shape.strokeBorder(.white.opacity(0.16), lineWidth: 2) }
            }
            .padding(.horizontal, -12)
            .padding(.bottom, 12)
    }
}

/// The dot and the connected count. Its own view because the count follows
/// people joining and leaving, and that shouldn't redraw chat with it.
private struct ConnectionLabel: View {
    var vm: BigscreenViewModel

    var body: some View {
        Circle()
            .fill(vm.connected ? .green : .red)
            .frame(width: 11, height: 11)
        Text(vm.connected ? "\(vm.viewerCount.formatted()) connected" : vm.link.label)
            .font(.caption).foregroundStyle(.secondary)
            .monospacedDigit()
            .contentTransition(.numericText())
    }
}

struct ChatRailView: View {
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    var lineCache: LineCache
    var autoscroll: Bool
    var scrollTarget: UUID?
    /// As drawn, which can differ from the setting beside a cropped picture.
    var chatWidth: CGFloat
    /// A short strip under a wide picture: only the latest lines (and a poll).
    var compact = false
    /// Against the screen's edge rather than inside a panel.
    var flush = false
    /// Following live chat scrolls to the bottom edge, never to a line by id.
    /// Scrolling a lazy stack to a line has SwiftUI estimate every row above
    /// it, and in the short wide strip under a film those estimates never
    /// settled: the TV spun in layout, chat froze and the remote went dead
    /// while the film played on (hang reports, Dec 2026).
    @State private var position = ScrollPosition(edge: .bottom)

    private var header: some View {
        HStack(spacing: 10) {
            ConnectionLabel(vm: vm)
            if !autoscroll {
                Spacer(minLength: 0)
                Text(vm.pendingCount > 0 ? "Paused · \(vm.pendingCount) new" : "Paused")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            if vm.pinIsHidden {
                Spacer(minLength: 0)
                hiddenPinButton
            }
        }
        // Measured on screen: the caption draws 6pt inside its line at the
        // top and 4pt at the bottom. These make the gap above it match chat's
        // side margin, and the one below match the gap between cards.
        .padding(.top, -6)
        .padding(.bottom, 8)
    }

    /// Under a wide film the strip's right end: the connected count, and the
    /// poll, pin or post when there is one. Chat keeps the rest of the width.
    private var hasCard: Bool { vm.poll != nil || vm.shownPin != nil || vm.shownXPost != nil }
    private var sideWidth: CGFloat { compact ? (hasCard ? 760 : 280) : 0 }
    /// Chat's lines, beside the strip's side panel or not.
    private var lineWidth: CGFloat { chatWidth - 52 - sideWidth }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            chatColumn
            if compact {
                // The card is laid out at its full width from the start and
                // revealed as the panel opens, rather than squeezed while it
                // does. The clip leaves room for the card's own edges.
                sidePanel
                    .frame(width: sideWidth - 26, alignment: .trailing)
                    .padding(.horizontal, 12)
                    .clipped()
                    .padding(.horizontal, -12)
                    .padding(.leading, 26)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.3), value: sideWidth)
        .padding(.horizontal, 26)
        .padding(.top, compact ? 12 : 26)
        // Text keeps room under itself for letters that dip below the line,
        // so the same margin read as more at the bottom. Against the screen's
        // edge it sat noticeably high.
        .padding(.bottom, compact ? 12 : flush ? 18 : 26)
    }

    /// Newest at the bottom, beside chat's newest line.
    private static let cardWidth: CGFloat = 760 - 26

    private var sidePanel: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Spacer(minLength: 0)
            Group {
                if vm.poll != nil {
                    PollCard(vm: vm, wide: true)
                } else if let pin = vm.shownPin {
                    pinCard(pin, width: Self.cardWidth, lines: 3)
                } else if let post = vm.shownXPost {
                    XPostCard(post: post, size: vm.chatFontSize)
                }
            }
            .frame(width: Self.cardWidth)
            .transition(.opacity)
            if !autoscroll {
                Text(vm.pendingCount > 0 ? "Paused · \(vm.pendingCount) new" : "Paused")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
            // Against the screen's edge, like chat's lines on the left, and
            // in the same place whether or not a card is up.
            HStack(spacing: 14) {
                if vm.pinIsHidden { hiddenPinButton }
                ConnectionLabel(vm: vm)
            }
            // The caption draws 4pt inside its line at the bottom.
            .padding(.bottom, -4)
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private var chatColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !compact { header }
            if !compact, let post = vm.shownXPost { XPostCard(post: post, size: vm.chatFontSize) }
            if !compact, let pin = vm.shownPin { pinCard(pin, width: chatWidth - 52) }

            if !compact { PollCard(vm: vm) }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(vm.items) { item in
                            Group {
                                if case .combo(_, let emote, let count, _) = item {
                                    ComboRow(emote: emote, count: count,
                                             height: vm.chatFontSize,
                                             store: emotes)
                                } else if case .message(let dl) = item, dl.broadcast {
                                    broadcastRow(item)
                                } else {
                                    ChatLineLabel(
                                        attributed: lineCache.string(
                                            id: item.id,
                                            generation: emotes.generation + vm.glorp.looks + vm.themeChanges,
                                            size: vm.chatFontSize) {
                                                attributed(item)
                                            },
                                        width: lineWidth)
                                    .background { lineMark(item) }
                                }
                            }
                            .opacity(vm.isOffTopic(item) ? (mentionsMe(item) ? 0.72 : 0.32) : 1)
                            .id(item.id)
                        }
                    }
                }
                // The card above chat going away makes this taller all at once.
                // Without this, chat sits out of place until the next message.
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { _, _ in
                    guard autoscroll, !vm.items.isEmpty else { return }
                    position.scrollTo(edge: .bottom)
                }
                // Scrolled at all when the card above went, the position stayed
                // where it was and left empty space under the newest line.
                // Never show past the end.
                .onScrollGeometryChange(for: Bool.self) { g in
                    g.contentSize.height > g.containerSize.height
                        && g.contentOffset.y + g.containerSize.height > g.contentSize.height + g.contentInsets.bottom + 2
                } action: { _, pastEnd in
                    guard pastEnd, !vm.items.isEmpty else { return }
                    position.scrollTo(edge: .bottom)
                }
                .onChange(of: vm.items.last?.id) { _, id in
                    guard id != nil, autoscroll else { return }
                    // No animation: an animated scroll that restarts several
                    // times a second is what makes the text jump and settle.
                    position.scrollTo(edge: .bottom)
                }
                .scrollPosition($position)
                .scrollIndicators(.hidden)
                // tvOS doesn't clip a scroll view, so lines scrolled past the
                // top drew on behind the connected count and the cards.
                .clipped()
                .overlay {
                    if vm.items.isEmpty {
                        Text(vm.connected ? "Waiting for messages" : "Connecting to chat…")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                // Pins the view to the bottom as content grows. scrollTo alone
                // fires before layout settles, so a just-arrived line could be
                // half-clipped until the next message nudged it.
                .defaultScrollAnchor(.bottom)
                .onChange(of: scrollTarget) { _, id in
                    // Always lands with a line on the bottom edge, the place
                    // live chat sits, but glides there rather than jumping.
                    guard let id else { return }
                    withAnimation(.smooth(duration: 0.28)) {
                        proxy.scrollTo(id, anchor: .bottom)
                    }
                }
                .onChange(of: autoscroll) { _, following in
                    if following { position.scrollTo(edge: .bottom) }
                }
            }
        }
    }

    /// Builds one rail row: badges, nick in its flair colour, message with
    /// inline emotes — or a combo counter with no usernames at all.

    private var pinFocused: Bool { vm.railActive && vm.railFocus == .pin }

    private var pinExtraAbove: CGFloat {
        ChatText.size = vm.chatFontSize
        return ChatText.extraAbove
    }

    private func pinMark(_ focused: Bool) -> some View {
        Image(systemName: "pin.fill")
            .font(.system(size: vm.chatFontSize * 0.65))
            .foregroundStyle(focused ? .black : .secondary)
            .frame(width: vm.chatFontSize * 1.35, height: vm.chatFontSize * 1.35)
            .background(focused ? .white : .white.opacity(0.1), in: .circle)
    }

    /// Stands in for a hidden pin, so it can be brought back.
    private var hiddenPinButton: some View {
        pinMark(pinFocused)
            .frame(height: 1)
    }

    /// Drawn like any other line, so its emotes and links work, and the same
    /// width, so its text lines up with chat's. Capped, because a long pin
    /// shouldn't crowd out chat.
    /// `width` is the card's, of which the pin mark takes a little.
    private func pinCard(_ pin: DisplayLine, width: CGFloat, lines: CGFloat = 4) -> some View {
        let item = ChatItem.message(pin)
        let pinTextWidth = width - vm.chatFontSize * 1.6
        return ChatLineLabel(
            attributed: lineCache.string(id: item.id, generation: emotes.generation + vm.glorp.looks + vm.themeChanges,
                                         size: vm.chatFontSize) { attributed(item) },
            width: pinTextWidth)
            .frame(width: pinTextWidth)
            .frame(maxHeight: (vm.chatFontSize * 1.62).rounded() * lines, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .clipped()
            // Same margin above the text as below it.
            .padding(.top, -pinExtraAbove)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) { pinMark(pinFocused) }
            .chatCard(focused: pinFocused)
    }

    /// The site's yellow-bordered box for an announcement from chat, with its
    /// megaphone.
    private func broadcastRow(_ item: ChatItem) -> some View {
        let size = vm.chatFontSize
        let textWidth = lineWidth - size * 2.6 - 24
        return HStack(alignment: .center, spacing: 12) {
            ChatLineLabel(
                attributed: lineCache.string(id: item.id, generation: emotes.generation + vm.glorp.looks + vm.themeChanges,
                                             size: size) { attributed(item) },
                width: textWidth)
                .frame(width: textWidth, alignment: .leading)
                .padding(.top, -pinExtraAbove)
            Image(systemName: "megaphone")
                .font(.system(size: size * 0.95))
                .foregroundStyle(.primary.opacity(0.85))
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(width: lineWidth, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Self.broadcastYellow, lineWidth: 3))
        .padding(.vertical, 4)
    }

    /// Behind a line that mentions you, and Glorp's highlight for chat from
    /// people watching a stream: a tint with a bar down its left edge.
    /// A line about you stays readable from someone watching something else:
    /// a little greyed, rather than dimmed like the rest.
    private func mentionsMe(_ item: ChatItem) -> Bool {
        if case .message(let dl) = item { return vm.mentionsMe(dl.line) }
        return false
    }

    @ViewBuilder private func lineMark(_ item: ChatItem) -> some View {
        if case .message(let dl) = item {
            let stream = vm.glorp.highlight(dl.line.watching).map { Color(ChatText.uiColor(hex: $0)) }
            let mention = vm.mentionsMe(dl.line)
                || (vm.isHighlighted(dl.line.nick) && !vm.isMe(dl.line.nick))
            if mention || stream != nil {
                ZStack(alignment: .leading) {
                    if mention { Color(vm.mentionColor) } else if let stream { stream.opacity(0.18) }
                    if let bar = stream ?? (mention ? vm.chatTheme.mentionBar.map { Color($0) } : nil) {
                        bar.frame(width: 4)
                    }
                }
                .padding(.horizontal, -8).padding(.vertical, -3)
            }
        }
    }

    /// The site's colour for these.
    private static let broadcastYellow = Color(red: 0.95, green: 0.85, blue: 0.13)

    private func attributed(_ item: ChatItem) -> NSAttributedString {
        ChatText.size = vm.chatFontSize
        ChatText.theme = vm.chatTheme
        ChatText.greentext = vm.greentextColor
        let theme = vm.chatTheme
        let out = NSMutableAttributedString()

        switch item {
        case .combo(_, let emote, let count, _):
            out.append(ChatText.plain("\(emote) x\(count)", theme.text, bold: true))
            return out

        case .message(let dl):
            // As on the site: `/me` is italic with no colon, and someone
            // following themselves gets a `>` in place of their name.
            let action = dl.line.text.lowercased().hasPrefix("/me ")
            let text = action ? String(dl.line.text.dropFirst(4)) : dl.line.text
            let continued = dl.previousNick?.lowercased() == dl.line.nick.lowercased()

            if dl.broadcast {
                // No sender: the box says who it's from.
            } else if continued {
                out.append(ChatText.plain("> ", theme.dim.withAlphaComponent(0.6)))
            } else {
                for url in dl.style.badges {
                    if let img = emotes.badge(url) {
                        out.append(ChatText.attachment(img, height: 24))
                        out.append(ChatText.plain(" ", .clear))
                    }
                }
                // An emoji someone put before this name in Glorp.
                if let icon = vm.glorp.nameIcons[dl.line.nick.lowercased()] {
                    out.append(ChatText.plain(icon + " ", theme.text))
                }
                out.append(dl.style.rainbow
                           ? ChatText.rainbowNick(dl.line.nick)
                           : ChatText.plain(dl.line.nick,
                                            ChatText.uiColor(hex: dl.style.colorHex),
                                            bold: true))
                out.append(ChatText.plain(action ? " " : ": ", theme.dim))
            }

            let words = text.split(separator: " ", omittingEmptySubsequences: true)
                .map(String.init)
            // Greentext is a perk: subscribers and staff only, as on the site.
            let green = text.hasPrefix(">")
                && !Set(dl.line.features).isDisjoint(with: ["subscriber", "moderator", "protected", "admin"])
            let textColor = green ? ChatText.greentext : theme.text
            // Every emote in the message at once: how each is drawn can depend
            // on the others beside it.
            var looks = emotes.looks(EmoteContext(
                username: dl.line.nick, flairs: dl.line.features,
                previousUsername: dl.previousNick,
                emotes: words.filter(emotes.isEmote)))[...]

            for (i, word) in words.enumerated() {
                if i > 0 { out.append(ChatText.plain(" ", textColor, italic: action)) }
                if emotes.isEmote(word), let look = looks.popFirst() {
                    out.append(ChatText.emote(look, store: emotes))
                } else if ChatText.isLink(word) {
                    out.append(ChatText.link(word))
                } else {
                    out.append(ChatText.plain(word, textColor, italic: action))
                }
            }
            out.addAttribute(.shadow, value: ChatText.lift,
                             range: NSRange(location: 0, length: out.length))
            return out
        }
    }


}

/// A shine that sweeps across text again and again, for something on its way.
/// The text stays readable underneath, since its name is already known.
private struct Shimmer: ViewModifier {
    var active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            // Dimmer while it waits, so the shine has something to show against.
            .opacity(active ? 0.45 : 1)
            .overlay {
            if active {
                TimelineView(.animation(paused: reduceMotion)) { timeline in
                    let period = 1.4
                    let t = timeline.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: period) / period
                    GeometryReader { box in
                        let band = box.size.width * 0.5
                        LinearGradient(colors: [.clear, .white.opacity(0.9), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: band)
                            .offset(x: -band + (box.size.width + band) * t)
                    }
                    .mask(content)
                    .opacity(reduceMotion ? 0 : 1)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: active)
    }
}

private extension View {
    func shimmer(_ active: Bool) -> some View { modifier(Shimmer(active: active)) }
}

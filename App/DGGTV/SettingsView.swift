import SwiftUI
import CoreImage
import DGGKit

/// Laid out like the tvOS Settings app: an explanatory panel on the left that
/// follows focus, and compact grouped rows on the right.
/// Opened with play/pause; Menu closes it.
struct SettingsView: View {
    @Bindable var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    @Binding var chatVisible: Bool
    /// From someone's card in People or Mentions: go and watch what they are.
    var onWatch: (EmbedRef) -> Void
    var onClose: () -> Void

    private enum Field: Hashable {
        case account, glorp, people, mentions, showChat, darkenChat, chatSide, chatMode, oled, theme, chatWidth, fontSize
        case preview, barDelay, latency, minimizeLatency, cropBars, captions, followHosts, about
        case done
    }

    @FocusState private var focus: Field?
    @Environment(\.appTheme) private var theme

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
    @State private var enteringKey = false
    @State private var showingProfile = false
    @State private var keyDraft = ""
    @State private var glorpMenu = false
    @State private var people: PeopleScreen.Source?

    var body: some View {
        HStack(alignment: .top, spacing: 70) {
            info
                .frame(width: 620, alignment: .leading)
            controls
                .frame(maxWidth: .infinity)
        }
        .padding(.leading, 80)
        .padding(.trailing, 50)
        .padding(.vertical, 60)
        // NO rounded panel and NO clip: Apple's own Settings is full-bleed.
        // See `focusRoom` for the clip the List itself applies.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(theme.background.map { Color($0).opacity(0.75) } ?? .black.opacity(0.55))
                .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showingProfile) {
            ProfileScreen(vm: vm, onChangeKey: {
                showingProfile = false
                keyDraft = ""
                enteringKey = true
            }, onClose: { showingProfile = false })
        }
        .fullScreenCover(item: $people) { source in
            PeopleScreen(vm: vm, emotes: emotes, source: source,
                         onWatch: { ref in people = nil; onWatch(ref) },
                         onClose: { people = nil })
        }
        .alert("Glorp sync", isPresented: $glorpMenu) {
            Button("Sync Now") { Task { await vm.glorp.sync() } }
            Button("Disconnect", role: .destructive) { Task { await vm.glorp.disconnect() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Syncing as \(vm.glorp.nick ?? ""). Each setting goes whichever way it last changed.")
        }
        #if DEBUG
        // Dev hook: straight into People once chat has had a moment.
        .task {
            guard ProcessInfo.processInfo.environment["DGGTV_OPEN_PEOPLE"] != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            people = .chat
        }
        // Dev hook: opens on Glorp sync, already waiting for the phone.
        .task {
            guard ProcessInfo.processInfo.environment["DGGTV_GLORP_CONNECT"] != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            focus = .glorp
            vm.glorp.connect()
        }
        #endif
        // Leaving the row stops waiting for the phone.
        .onChange(of: focus) { _, now in if now != .glorp { vm.glorp.cancelConnect() } }
        .alert("DGG Login Key", isPresented: $enteringKey) {
            SecureField("Login Key", text: $keyDraft)
            Button("Save") {
                // Empty means nothing was typed. Signing out is its own button.
                if !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    vm.setLoginKey(keyDraft)
                }
            }
            if vm.hasLoginKey {
                Button("Sign Out", role: .destructive) { vm.setLoginKey(nil) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create one on destiny.gg under Profile, then Developer. "
                 + "It's kept in this Apple TV's Keychain.")
        }
    }

    // MARK: - Left: what the focused row does

    private var info: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Settings").font(.system(size: 62, weight: .bold))
            // One block, so moving between rows crossfades instead of the
            // text cutting over.
            VStack(alignment: .leading, spacing: 22) {
                Text(title).font(.title3).foregroundStyle(.primary)
                Text(detail)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if focus == .glorp, let url = vm.glorp.signInURL, let qr = Self.qr(url.absoluteString) {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 260, height: 260)
                        .padding(14)
                        .background(.white, in: .rect(cornerRadius: 16))
                        .padding(.top, 10)
                }
                if focus == .about, let qr = Self.sourceQR {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 220, height: 220)
                        .padding(14)
                        .background(.white, in: .rect(cornerRadius: 16))
                        .padding(.top, 10)
                    Text(Self.source).font(.callout).foregroundStyle(.tertiary)
                }
            }
            .id(focus)
            .transition(.opacity)

            Spacer(minLength: 0)
        }
        .animation(.easeOut(duration: 0.18), value: focus)
    }

    private static let source = "github.com/murdrd00/dgg-tv"

    /// Drawn once: a QR code for the source, since the TV can't open links.
    private static let sourceQR: UIImage? = qr("https://" + source)

    private static func qr(_ text: String) -> UIImage? {
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(text.utf8), forKey: "inputMessage")
        filter?.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter?.outputImage,
              let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private var glorpValue: String {
        if vm.glorp.syncing { return "Syncing…" }
        if let nick = vm.glorp.nick { return nick }
        return vm.glorp.signInURL != nil ? "Waiting…" : "Off"
    }

    private var glorpDetail: String {
        let what = "Name icons, hidden phrases and flairs, stream rules, other embeds' chat and the TV's look, shared with Glorp, the app and userscript by StrawWaffle. Sync runs on his server, used with his permission."
        if vm.glorp.signInURL != nil {
            return "Scan with your phone and sign in on destiny.gg. This finishes by itself."
        }
        if vm.glorp.connected {
            let how = "Each setting goes whichever way it last changed: change it here and it goes to Glorp, change it in Glorp and it comes here. The TV has its own look in Glorp, named TV, so its theme never changes your phone's. This syncs by itself every 5 minutes and after a change."
            return what + "\n\n" + how + (vm.glorp.status.map { "\n\n" + $0 } ?? "")
        }
        return what + " Signs in on destiny.gg with your phone." + (vm.glorp.status.map { "\n\n" + $0 } ?? "")
    }

    private var title: String {
        switch focus {
        case .account:     return vm.hasLoginKey ? "Profile" : "DGG account"
        case .glorp:       return "Glorp sync"
        case .people:      return "People"
        case .mentions:    return "Mentions"
        case .showChat:    return "Show chat"
        case .darkenChat:  return "Darken other embeds' chat"
        case .chatSide:    return "Chat side"
        case .chatMode:    return "Chat style"
        case .oled:        return "OLED black"
        case .theme:       return "Theme"
        case .chatWidth:   return "Chat width"
        case .fontSize:    return "Font size"
        case .preview:     return "Preview on Home"
        case .barDelay:    return "Hide embed bar after"
        case .latency:     return "Latency counter"
        case .minimizeLatency:    return "Minimize latency"
        case .cropBars:           return "Crop black bars"
        case .captions:           return "Captions"
        case .followHosts: return "Follow hosts"
        case .about:       return "About DGGTV"
        case .done, nil:   return "Done"
        }
    }

    private var detail: String {
        switch focus {
        case .account where vm.hasLoginKey:
            return "Your destiny.gg Membership Card, and the account. Change the "
                 + "Login Key or sign out from there."
        case .account:
            return "Sign in with a Login Key from destiny.gg, under Profile then "
                 + "Developer. Used for poll votes only."
        case .glorp:           return glorpDetail
        case .people:
            return "Everyone who's spoken since the app opened, newest first. Each has their card: "
                 + "what they're watching, their Membership Card, and Highlight or Ignore."
        case .mentions:
            return "Lines that mention you, from polecat.me's chat logs. Each has the sender's card."
        case .showChat:        return "Polls still show with chat hidden."
        case .darkenChat:      return "Dims messages from people watching another embed."
        case .chatSide:        return "Left or right."
        case .chatMode:        return "Overlay sits over the video. Pinned sits beside it."
        case .oled:            return "Pinned chat on pure black instead of dark grey, so an OLED TV switches those pixels off."
        case .theme:
            return "The app's colours, from Glorp's themes by StrawWaffle. With Glorp sync on, this is the "
                 + "TV's own look profile in Glorp, mention and greentext colours included."
        case .chatWidth:       return "Width of the chat column."
        case .fontSize:        return "Chat text and emote size."
        case .preview:         return "Plays the highlighted embed, muted, behind the list."
        case .barDelay:        return "How long the embed bar stays up. All the way up is never."
        case .latency:         return "Seconds behind live, top right. Auto-hide follows the embed bar."
        case .minimizeLatency: return "Kick only. Off runs about 15 seconds behind."
        case .cropBars:        return "With chat pinned, zooms in when a stream has black bars built in, like a 4:3 show sent as widescreen. Chat widens or narrows a little when that lets the picture fit exactly, and moves underneath a wide film."
        case .captions:
            return "Live English captions under the picture, made on this Apple TV from the stream's sound. "
                 + "The first time, a speech model downloads (about 40 MB on older TVs). Not for AV1 streams."
        case .followHosts:
            return "Switches when the mods host something or Destiny goes live. "
                 + "Ask offers it first."
        case .about:
            return "Unofficial fan app by murdrd. Version \(version). Scan for the source.\n\n"
                 + "Glorp sync by StrawWaffle, github.com/StrawWaffle/glorp.\n\n"
                 + "AV1 playback uses dav1d, © 2018-2019 VideoLAN and dav1d authors, BSD 2-Clause licence.\n\n"
                 + "Captions can use whisper.cpp, © 2023-2026 The ggml authors, and OpenAI's Whisper model, MIT licence."
        case .done, nil:       return "Or press Menu."
        }
    }

    // MARK: - Right: the controls

    private var controls: some View {
        List {
            Section("Account") {
                if vm.hasLoginKey {
                    // One row: the card, changing the key and signing out are inside.
                    ValueRow(label: "Profile", value: vm.accountLabel) {
                        showingProfile = true
                    }
                        .focused($focus, equals: .account)
                } else {
                    ValueRow(label: "DGG account", value: vm.accountLabel) {
                        keyDraft = ""
                        enteringKey = true
                    }
                        .focused($focus, equals: .account)
                }
                ValueRow(label: "Glorp sync", value: glorpValue) {
                    if vm.glorp.connected { glorpMenu = true }
                    else if vm.glorp.signInURL != nil { vm.glorp.cancelConnect() }
                    else { vm.glorp.connect() }
                }
                    .focused($focus, equals: .glorp)
            }
            Section("Chat") {
                ValueRow(label: "People", value: "\(vm.recentChatters.count)") { people = .chat }
                    .focused($focus, equals: .people)
                if vm.accountName != nil {
                    ValueRow(label: "Mentions", value: "") { people = .mentions }
                        .focused($focus, equals: .mentions)
                }
                SwitchRow(label: "Show chat", isOn: $chatVisible)
                    .focused($focus, equals: .showChat)
                SwitchRow(label: "Darken other embeds' chat", isOn: $vm.darkensOtherEmbeds)
                    .focused($focus, equals: .darkenChat)
                ValueRow(label: "Chat side", value: vm.chatSide.label) {
                    vm.chatSide = vm.chatSide.next
                }
                    .focused($focus, equals: .chatSide)
                ValueRow(label: "Chat style", value: vm.chatMode.label) {
                    vm.chatMode = vm.chatMode.next
                }
                    .focused($focus, equals: .chatMode)
                if vm.chatMode == .pinned {
                    SwitchRow(label: "OLED black", isOn: $vm.oledChat)
                        .focused($focus, equals: .oled)
                }
                ValueRow(label: "Theme", value: vm.chatTheme.label) {
                    vm.chatThemeName = ChatTheme.after(vm.chatThemeName).id
                }
                    .focused($focus, equals: .theme)
                SliderRow(label: "Width", value: $vm.chatWidth,
                          range: 380...760, step: 20)
                    .focused($focus, equals: .chatWidth)
                SliderRow(label: "Font size", value: $vm.chatFontSize,
                          range: 15...34, step: 1)
                    .focused($focus, equals: .fontSize)
            }

            Section("Embeds") {
                SwitchRow(label: "Preview on Home", isOn: $vm.previewOnHome)
                    .focused($focus, equals: .preview)
                SliderRow(label: "Bar auto-hide", value: $vm.barAutoHideSeconds,
                          range: 2...BigscreenViewModel.barNeverHides, step: 1) {
                    $0 >= BigscreenViewModel.barNeverHides ? "Never" : "\(Int($0))s"
                }
                    .focused($focus, equals: .barDelay)
                ValueRow(label: "Latency counter", value: vm.latencyCounter.label) {
                    vm.latencyCounter = vm.latencyCounter.next
                }
                    .focused($focus, equals: .latency)
                SwitchRow(label: "Minimize latency", isOn: $vm.minimizesLatency)
                    .focused($focus, equals: .minimizeLatency)
                SwitchRow(label: "Crop black bars", isOn: $vm.cropsBars)
                    .focused($focus, equals: .cropBars)
                SwitchRow(label: "Captions", isOn: $vm.captionsOn)
                    .focused($focus, equals: .captions)
                ValueRow(label: "Follow hosts", value: vm.hostFollowing.label) {
                    vm.hostFollowing = vm.hostFollowing.next
                }
                    .focused($focus, equals: .followHosts)
            }

            Section("About") {
                ValueRow(label: "About DGGTV", value: version) {}
                    .focused($focus, equals: .about)
            }

            Section {
                Button(action: onClose) { FocusInk { Text("Done") } }
                    .focused($focus, equals: .done)
            }
        }
        .listStyle(.grouped)
        .focusRoom()
    }

}


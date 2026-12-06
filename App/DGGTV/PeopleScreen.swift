import SwiftUI
import DGGKit

/// Settings → People and Mentions: a list on the left, and on the right the
/// card for whoever the list is on, as the site's user menu shows it. Right
/// from the list reaches the card's buttons.
struct PeopleScreen: View {
    enum Source: Identifiable { case chat, mentions; var id: Self { self } }

    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    var source: Source
    var onWatch: (EmbedRef) -> Void
    var onClose: () -> Void

    /// The person the card is for: the last row the list was on.
    @State private var chosen: String?
    @State private var mentions: [Mentions.Line]?
    @State private var mentionsFailed = false

    private struct Row: Identifiable {
        let id: String
        let nick: String
        let text: String
        let at: Date
        let style: FlairStyle
    }

    /// Who'd spoken as the screen opened. Kept still, or every new line in
    /// chat would reshuffle the list under the remote.
    @State private var chatters: [DisplayLine] = []

    private var rows: [Row] {
        switch source {
        case .chat:
            return chatters.map {
                Row(id: $0.line.nick, nick: $0.line.nick, text: $0.line.text, at: $0.line.at, style: $0.style)
            }
        case .mentions:
            return (mentions ?? []).map {
                Row(id: "\($0.id)", nick: $0.nick, text: $0.text, at: $0.at,
                    style: vm.style(features: $0.flairs))
            }
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 60) {
            VStack(alignment: .leading, spacing: 24) {
                Text(source == .chat ? "People" : "Mentions").font(.system(size: 62, weight: .bold))
                list
            }
            .frame(width: 640, alignment: .leading)
            .focusSection()

            Group {
                if let chosen {
                    UserPanel(nick: chosen, vm: vm, emotes: emotes, onWatch: onWatch)
                        .id(chosen.lowercased())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.top, 100)
            // Right from any row in the list lands on the buttons.
            .focusSection()
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            Rectangle().fill(.ultraThinMaterial).overlay(.black.opacity(0.55)).ignoresSafeArea()
        }
        .onExitCommand(perform: onClose)
        .onAppear { if source == .chat { chatters = vm.recentChatters } }
        .task {
            guard source == .mentions, let me = vm.accountName else { return }
            mentions = await Mentions.page(me)
            mentionsFailed = mentions == nil
        }
    }

    @ViewBuilder private var list: some View {
        if source == .mentions, vm.accountName == nil {
            note("Sign in to see who's mentioned you.")
        } else if source == .mentions, mentionsFailed {
            note("Couldn't reach polecat.me. Try again in a minute.")
        } else if source == .mentions, mentions == nil {
            ProgressView().frame(maxWidth: .infinity)
        } else if rows.isEmpty {
            note(source == .chat ? "No one has said anything yet." : "No mentions yet.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(rows) { row in
                        PersonRow(nick: row.nick, text: row.text, at: row.at, style: row.style,
                                  emotes: emotes, showsTime: source == .mentions) {
                            chosen = row.nick
                        }
                    }
                }
                .padding(.vertical, 20).padding(.horizontal, 24)
            }
            .padding(.horizontal, -24)
            .scrollClipDisabled()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.body).foregroundStyle(.secondary)
    }
}

/// One line of the list: badges, the name in its colour, and what they said.
private struct PersonRow: View {
    let nick: String
    let text: String
    let at: Date
    let style: FlairStyle
    var emotes: EmoteImageStore
    var showsTime: Bool
    var onFocus: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        Button {} label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Badges(style: style, emotes: emotes, height: 26)
                    Text(nick).font(.system(size: 28, weight: .bold))
                        .foregroundStyle(Color(ChatText.uiColor(hex: style.colorHex)))
                    if showsTime {
                        Spacer(minLength: 8)
                        Text(at, format: .relative(presentation: .numeric))
                            .font(.system(size: 20)).foregroundStyle(.secondary)
                    }
                }
                Text(text).font(.system(size: 24)).lineLimit(2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .buttonStyle(.card)
        .focused($focused)
        .onChange(of: focused) { _, on in if on { onFocus() } }
    }
}

private struct Badges: View {
    let style: FlairStyle
    var emotes: EmoteImageStore
    var height: CGFloat

    var body: some View {
        ForEach(style.badges, id: \.self) { url in
            if let img = emotes.badge(url) {
                Image(uiImage: img).resizable().scaledToFit().frame(height: height)
            }
        }
    }
}

/// Who someone is: the site's word on them, what they're watching, their
/// Membership Card, and what they've said since the app opened.
private struct UserPanel: View {
    let nick: String
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    /// After Select on what they're watching: the stream is switched, so
    /// this screen gets out of the way.
    var onWatch: (EmbedRef) -> Void

    @State private var lookup: UserInfo.Lookup?
    @State private var card: ProfileCard?
    @State private var cardLoaded = false

    private var info: UserInfo? {
        if case .found(let i) = lookup { return i }
        return nil
    }

    private var said: [DisplayLine] { Array(vm.said(by: nick).prefix(8)) }

    private var style: FlairStyle {
        if let s = said.first?.style { return s }
        return info.map { vm.style(features: $0.features) } ?? .plain
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            header
            actions
            HStack(alignment: .top, spacing: 40) {
                if let card {
                    // The full-size card, scaled to sit beside what they've said.
                    TVIDCard(card: card, flipped: false)
                        .scaleEffect(0.56, anchor: .topLeading)
                        .frame(width: 560, height: 330, alignment: .topLeading)
                        .transition(.opacity)
                }
                history
            }
        }
        .task {
            async let site = UserInfo.look(up: nick)
            async let page = ProfileCard.load(name: nick)
            let found = await site
            withAnimation(.easeOut(duration: 0.2)) { lookup = found }
            let loaded = await page
            withAnimation(.easeOut(duration: 0.2)) { card = loaded; cardLoaded = true }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Badges(style: style, emotes: emotes, height: 34)
                Text(info?.nick ?? nick).font(.system(size: 48, weight: .bold))
                    .foregroundStyle(Color(ChatText.uiColor(hex: style.colorHex)))
            }
            if !style.labels.isEmpty {
                Text(style.labels.joined(separator: " · "))
                    .font(.system(size: 22)).foregroundStyle(.secondary).lineLimit(2)
            }
            switch lookup {
            case .notFound:
                Text("No such user on the site.").font(.system(size: 22)).foregroundStyle(.secondary)
            case .found(let i):
                let facts = [i.joined.map { "Joined \($0.formatted(.dateTime.day().month(.wide).year()))" },
                             i.age.map { "Age \($0)" }, i.gender].compactMap { $0 }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · ")).font(.system(size: 22)).foregroundStyle(.secondary)
                }
                // The card has its own bio, so it isn't said twice.
                if let bio = i.bio, card?.bio == nil {
                    Text(bio).font(.system(size: 24)).lineLimit(3).padding(.top, 4)
                }
            default:
                EmptyView()
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 24) {
            if let ref = info?.watching ?? vm.watching(nick) {
                let here = ref == vm.selected && vm.isWatching
                Button { onWatch(ref) } label: {
                    HStack(spacing: 12) {
                        PlatformIcon(platform: ref.platform).frame(width: 30, height: 30)
                        Text(here ? "Watching the same" : "Watching \(vm.name(for: ref))").lineLimit(1)
                    }
                }
                .disabled(here)
            }
            if !vm.isMe(nick) {
                let lit = vm.isHighlighted(nick)
                Button { vm.toggleHighlight(nick) } label: {
                    Label(lit ? "Highlighted" : "Highlight", systemImage: lit ? "star.fill" : "star")
                }
                let ignored = vm.isIgnored(nick)
                Button { vm.setIgnored(nick, !ignored) } label: {
                    Label(ignored ? "Unignore" : "Ignore", systemImage: "eye.slash")
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 14) {
            if said.isEmpty {
                Text(vm.isIgnored(nick) ? "Ignored, so nothing they say shows."
                                        : "Nothing from \(nick) since the app opened.")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
            }
            ForEach(said) { d in
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.line.at, format: .dateTime.hour().minute())
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                    Text(d.line.text).font(.system(size: 24)).lineLimit(3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

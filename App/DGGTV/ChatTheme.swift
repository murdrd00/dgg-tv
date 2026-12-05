import UIKit

/// Chat's colours: destiny.gg's, or one of the themes from StrawWaffle's
/// Glorp (its `Theme.kt` and userscript), by the names Glorp syncs them
/// under. Only the dark ones: chat sits over the video or beside it in a dark
/// room, and its cards are drawn in white. A light theme picked for the TV in
/// Glorp shows as its dark version.
struct ChatTheme: Equatable {
    let id: String
    let label: String
    /// Pinned chat's background; nil keeps the TV's dark grey.
    let background: UIColor?
    let text: UIColor
    let dim: UIColor
    let green: UIColor
    let link: UIColor
    let mention: UIColor
    /// A bar down the left of a line that mentions you.
    let mentionBar: UIColor?

    static let site = ChatTheme(
        id: "", label: "destiny.gg", background: nil,
        text: .white, dim: UIColor.white.withAlphaComponent(0.6),
        green: hex("#6ca528"), link: UIColor(red: 0.42, green: 0.72, blue: 1, alpha: 1),
        mention: hex("#06263e"), mentionBar: nil)

    static let all: [ChatTheme] = [
        site,
        ChatTheme(id: "Glorp", label: "Glorp", background: hex("#0a0f08"),
                  text: hex("#eef6e4"), dim: hex("#9eb38c"), green: hex("#8bd450"),
                  link: hex("#b7fa44"), mention: hex("#1f2b0f"), mentionBar: hex("#b7fa44")),
        ChatTheme(id: "DestinyClassic", label: "destiny.gg classic", background: hex("#111111"),
                  text: hex("#dbdbdb"), dim: hex("#8c8c8c"), green: hex("#6ca528"),
                  link: hex("#12a0cb"), mention: hex("#1c2733"), mentionBar: hex("#839cb3")),
        ChatTheme(id: "AerithDark", label: "Aerith", background: hex("#2b3444"),
                  text: hex("#f1ecda"), dim: hex("#b6ae98"), green: hex("#85d28b"),
                  link: hex("#7bc3e9"), mention: hex("#27463f"), mentionBar: hex("#6de1c1")),
    ]

    /// The theme a synced name means here. "Destiny" is Glorp's name for the
    /// site as it is.
    static func named(_ id: String) -> ChatTheme {
        let dark = ["GlorpLight": "Glorp", "AerithLight": "AerithDark"][id] ?? id
        return all.first { $0.id == dark } ?? site
    }

    /// The one after this, for Settings.
    static func after(_ id: String) -> ChatTheme {
        let i = all.firstIndex(of: named(id)) ?? 0
        return all[(i + 1) % all.count]
    }

    private static func hex(_ s: String) -> UIColor { ChatText.uiColor(hex: s) }
}

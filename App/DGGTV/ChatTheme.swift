import UIKit

/// The app's colours: its own, or one of the themes from StrawWaffle's
/// Glorp (its `Theme.kt` and userscript), by the names Glorp syncs them
/// under. A light one turns the whole app to the system's light look.
struct ChatTheme: Equatable {
    let id: String
    let label: String
    var light = false
    /// Pinned chat's background and the tint of every panel; nil keeps the
    /// TV's own.
    let background: UIColor?
    /// Cards: pins, polls, posts.
    let raised: UIColor?
    /// Home's slowly moving background, three rows of three.
    let backdrop: [UIColor]?
    let text: UIColor
    let dim: UIColor
    let green: UIColor
    let link: UIColor
    let mention: UIColor
    /// A bar down the left of a line that mentions you.
    let mentionBar: UIColor?

    static let site = ChatTheme(
        id: "", label: "Default", background: nil, raised: nil, backdrop: nil,
        text: .white, dim: UIColor.white.withAlphaComponent(0.6),
        green: hex("#6ca528"), link: UIColor(red: 0.42, green: 0.72, blue: 1, alpha: 1),
        mention: hex("#06263e"), mentionBar: nil)

    static let all: [ChatTheme] = [
        site,
        ChatTheme(id: "Glorp", label: "Glorp dark", background: hex("#0a0f08"), raised: hex("#1b2716"),
                  backdrop: mesh("#0a0f08", "#131b10", "#3d6b14", "#b7fa44"),
                  text: hex("#eef6e4"), dim: hex("#9eb38c"), green: hex("#8bd450"),
                  link: hex("#b7fa44"), mention: hex("#1f2b0f"), mentionBar: hex("#b7fa44")),
        ChatTheme(id: "GlorpLight", label: "Glorp light", light: true, background: hex("#fbfef5"), raised: hex("#d3e5bb"),
                  backdrop: mesh("#fbfef5", "#eef6e2", "#b7fa44", "#78b52a", light: true),
                  text: hex("#1c2a12"), dim: hex("#5d7249"), green: hex("#4e8f1a"),
                  link: hex("#3f7d12"), mention: hex("#eaf7d0"), mentionBar: hex("#78b52a")),
        ChatTheme(id: "DestinyClassic", label: "destiny.gg classic", background: hex("#111111"), raised: hex("#2b2b2b"),
                  backdrop: mesh("#111111", "#2c2c2c", "#3c4754", "#12a0cb"),
                  text: hex("#dbdbdb"), dim: hex("#8c8c8c"), green: hex("#6ca528"),
                  link: hex("#12a0cb"), mention: hex("#1c2733"), mentionBar: hex("#839cb3")),
        ChatTheme(id: "AerithLight", label: "Aerith light", light: true, background: hex("#faf8e8"), raised: hex("#dcd6b8"),
                  backdrop: mesh("#faf8e8", "#efecd8", "#6de1c1", "#308fd6", light: true),
                  text: hex("#5a4a38"), dim: hex("#918168"), green: hex("#55a637"),
                  link: hex("#308fd6"), mention: hex("#e4f6f0"), mentionBar: hex("#6de1c1")),
        ChatTheme(id: "AerithDark", label: "Aerith dark", background: hex("#2b3444"), raised: hex("#3b444e"),
                  backdrop: mesh("#1f2a3c", "#2b3444", "#3f6f9e", "#6de1c1"),
                  text: hex("#f1ecda"), dim: hex("#b6ae98"), green: hex("#85d28b"),
                  link: hex("#7bc3e9"), mention: hex("#27463f"), mentionBar: hex("#6de1c1")),
    ]

    /// The theme a synced name means here. "Destiny" is Glorp's name for the
    /// site as it is.
    static func named(_ id: String) -> ChatTheme {
        all.first { $0.id == id } ?? site
    }

    /// The one after this, for Settings.
    static func after(_ id: String) -> ChatTheme {
        let i = all.firstIndex(of: named(id)) ?? 0
        return all[(i + 1) % all.count]
    }

    private static func hex(_ s: String) -> UIColor { ChatText.uiColor(hex: s) }

    /// Home's background from a theme's page, its card, its deep accent and its
    /// bright one: mostly the page, with the colour pooling in two corners as
    /// the app's own does with blue and violet.
    private static func mesh(_ page: String, _ card: String, _ deep: String, _ bright: String,
                             light: Bool = false) -> [UIColor] {
        let p = hex(page), c = hex(card), d = hex(deep), b = hex(bright)
        // Shade toward black on a dark page, and only a little on a light one.
        let shade: UIColor = light ? c : .black
        return [p, c, d.mixed(with: p, light ? 0.55 : 0.3),
                p.mixed(with: shade, 0.3), c, b.mixed(with: p, light ? 0.7 : 0.62),
                p.mixed(with: shade, 0.5), p, d.mixed(with: p, light ? 0.65 : 0.45)]
    }
}

extension UIColor {
    /// This much of the way to `other`.
    func mixed(with other: UIColor, _ amount: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * amount, green: g1 + (g2 - g1) * amount,
                       blue: b1 + (b2 - b1) * amount, alpha: 1)
    }
}

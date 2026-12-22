import Foundation

/// The colours text is set in or sits on, as plain sRGB hex. Kept apart from
/// `Theme` so a test can hold every pair to a readable contrast (WCAG 4.5:1)
/// without a window: a colour that only looks right in dark mode fails there
/// instead of on someone's screen.
struct ThemePalette {
    var isDark: Bool

    var window: UInt32 { isDark ? 0x0E1116 : 0xF6F7F9 }
    var panel: UInt32 { isDark ? 0x161A21 : 0xFFFFFF }
    var textPrimary: UInt32 { isDark ? 0xE8ECF2 : 0x1B1F24 }
    var textSecondary: UInt32 { isDark ? 0x9AA4B2 : 0x5B6470 }

    /// The light variants are the same hues, darkened: the dark theme's blue and
    /// orange stop at 3.2:1 and 2.5:1 on white.
    var accent: UInt32 { isDark ? 0x4C8DFF : 0x1259DE }
    var warning: UInt32 { isDark ? 0xE0915A : 0x9C4F19 }

    /// Behind white labels, in both themes: deeper than the text colours above,
    /// which are too light to carry white in the dark theme.
    static let accentFill: UInt32 = 0x1F66E5
    static let warningFill: UInt32 = 0xB35C20

    /// Strength of a badge's own-colour background. Any stronger and the label
    /// sinks into it.
    static let badgeOpacity = 0.12
    var rowSelectedOpacity: Double { isDark ? 0.26 : 0.18 }

    /// A verdict in the chrome, next to text. The maps always paint
    /// `Verdict.tint`; on a white panel those tints are too pale to read, so the
    /// light theme takes a darker shade of the same hue.
    func verdict(_ verdict: Verdict) -> UInt32 {
        guard !isDark else {
            let c = verdict.tint
            let byte = { (v: Float) in UInt32((v * 255).rounded()) }
            return byte(c.x) << 16 | byte(c.y) << 8 | byte(c.z)
        }
        switch verdict {
        case .safe: return 0x287F46
        case .review: return 0xB05704
        case .keep: return 0x62718A
        }
    }
}

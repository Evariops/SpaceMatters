import SwiftUI

/// A hand-built dark palette (with a light variant) so the look is intentional
/// rather than inherited from system materials.
struct Theme {
    var isDark: Bool
    /// The interface size the user picked (`InterfaceScale`), 1 being the design's.
    var scale: CGFloat = 1

    /// Every text and symbol in the window takes its size from here, so that
    /// ⌘+ reaches all of them.
    func font(_ size: CGFloat, _ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: scaled(size), weight: weight, design: design)
    }
    /// A length that has to follow the text: a column holding figures, an icon's
    /// box, a card. Gaps and margins stay as they are and leave the text the room.
    func scaled(_ points: CGFloat) -> CGFloat { points * scale }
    /// AppKit draws its own text in segmented pickers, in fixed sizes only: the
    /// nearest one. Push buttons do better without it: they fit whatever font
    /// their label carries, but ignore one set around them.
    var controlSize: ControlSize { scale >= 1.25 ? .large : scale < 0.9 ? .small : .regular }

    private var palette: ThemePalette { ThemePalette(isDark: isDark) }

    var windowBackground: Color { Color(hex: palette.window) }
    var panelBackground: Color  { Color(hex: palette.panel) }
    var rowHover: Color         { isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04) }
    var rowSelected: Color      { accent.opacity(palette.rowSelectedOpacity) }
    var separator: Color        { isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10) }
    var textPrimary: Color      { Color(hex: palette.textPrimary) }
    var textSecondary: Color    { Color(hex: palette.textSecondary) }
    /// Blue for text, icons and outlines. Behind a white label, `accentFill`.
    var accent: Color           { Color(hex: palette.accent) }
    var accentFill: Color       { Color(hex: ThemePalette.accentFill) }
    /// Orange for text and icons. Behind a white label, `warningFill`.
    var warning: Color          { Color(hex: palette.warning) }
    var warningFill: Color      { Color(hex: ThemePalette.warningFill) }
    func verdictColor(_ verdict: Verdict) -> Color { Color(hex: palette.verdict(verdict)) }
    func badgeFill(_ color: Color) -> Color { color.opacity(ThemePalette.badgeOpacity) }
    var barTrack: Color         { isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.06) }
    var treemapBackground: Color { isDark ? Color(hex: 0x0A0C10) : Color(hex: 0xEAECEF) }
    var treemapBorder: Color    { isDark ? Color.black.opacity(0.45) : Color.white.opacity(0.55) }

    /// A warm-leaning, varied categorical palette (hues, in degrees). Tiles are
    /// coloured per-folder, so a region shows many hues rather than one — warmer
    /// and livelier than a single-family wash.
    static let paletteHues: [Double] = [
        6,   // red
        16,  // coral
        26,  // orange
        36,  // amber
        45,  // gold
        130, // green
        95,  // olive
        160, // teal-green
        190, // cyan
        205, // sky
        225, // blue
        255, // indigo
        282, // violet
        308, // purple
        330, // magenta
        348, // pink
    ]

    /// Stable, vivid color for a string (list bars, type swatches).
    func color(forHashable string: String, brightnessBoost: Double = 0) -> Color {
        let hue = Theme.paletteHues[Theme.stableIndex(string, Theme.paletteHues.count)]
        let sat = isDark ? 0.74 : 0.80
        let bri = min(0.98, (isDark ? 0.84 : 0.74) + brightnessBoost)
        return Color(hue: hue / 360, saturation: sat, brightness: bri)
    }

    /// Treemap tile color, keyed by the folder's **dominant file type** so the map
    /// reads with meaning and matches the File-types legend exactly (same hue per
    /// extension). `weight` (size relative to the biggest tile, 0…1) modulates
    /// brightness so heavy items glow and light ones sit back, while staying vivid.
    func treemapTypeColor(extName: String, weight: Double) -> Color {
        treemapTypeColor(hueIndex: Theme.stableIndex(extName, Theme.paletteHues.count), weight: weight)
    }

    /// Same as `treemapTypeColor(extName:weight:)` but keyed on the already-resolved
    /// palette index — lets the treemap memoise colours by `(hueIndex, weight)`
    /// without re-hashing an extension string on the resize hot path.
    func treemapTypeColor(hueIndex: Int, weight: Double) -> Color {
        let hue = Theme.paletteHues[hueIndex]
        let w = max(0, min(1, weight))
        let sat = isDark ? 0.74 : 0.80
        var bri = (isDark ? 0.60 : 0.56) + 0.30 * w
        if !isDark { bri *= 0.95 }
        bri = max(0.40, min(0.94, bri))
        return Color(hue: hue / 360, saturation: sat, brightness: bri)
    }

    /// Unified capacity-gauge colour (F6): the same green/orange/red thresholds
    /// everywhere (volumes and Kubernetes were 70/90 vs 70/85 before).
    static func usageColor(_ fraction: Double) -> Color {
        switch fraction {
        case ..<0.7: return Color(hex: 0x3FB950)   // green
        case ..<0.9: return Color(hex: 0xD29922)   // amber
        default:     return Color(hex: 0xF85149)   // red
        }
    }

    /// Continuous heat for a relative weight: the capacity gauges' green, amber
    /// and red, blended rather than stepped — a weight has no threshold to
    /// cross. Never colour alone: the bar's length carries the same value.
    static func heatColor(_ fraction: Double) -> Color {
        let stops: [(r: Double, g: Double, b: Double)] = [
            (0x3F, 0xB9, 0x50), (0xD2, 0x99, 0x22), (0xF8, 0x51, 0x49),
        ]
        let position = max(0, min(1, fraction)) * Double(stops.count - 1)
        let lower = min(Int(position), stops.count - 2)
        let t = position - Double(lower)
        let (a, b) = (stops[lower], stops[lower + 1])
        return Color(red: (a.r + (b.r - a.r) * t) / 255,
                     green: (a.g + (b.g - a.g) * t) / 255,
                     blue: (a.b + (b.b - a.b) * t) / 255)
    }

    /// A words-not-only-colour severity label for the same thresholds, so the
    /// gauge is legible without relying on hue (J10.2, colour-blindness).
    static func usageLevel(_ fraction: Double) -> String {
        switch fraction {
        case ..<0.7: return "OK"
        case ..<0.9: return "High"
        default:     return "Critical"
        }
    }

    // Deterministic (FNV-1a) so colors are stable across launches, unlike the
    // per-process-seeded standard Hasher.
    private static func fnv(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return h
    }
    static func stableIndex(_ s: String, _ count: Int) -> Int {
        Int(fnv(s) % UInt64(count))
    }
    static func stableUnit(_ s: String) -> Double {
        Double((fnv(s) >> 13) % 1000) / 1000.0
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme(isDark: true)
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

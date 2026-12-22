import Testing
import Foundation
@testable import SpaceMatters

/// Every colour the app sets text in, on every background it sets it on, held to
/// WCAG AA for small text: 4.5:1. Most labels here are 9–12 pt.
@Suite struct ThemeContrastTests {
    private static let minimum = 4.5
    private static let themes = [ThemePalette(isDark: true), ThemePalette(isDark: false)]

    private typealias RGB = (r: Double, g: Double, b: Double)

    private func rgb(_ hex: UInt32) -> RGB {
        (Double(hex >> 16 & 0xFF) / 255, Double(hex >> 8 & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }

    /// `top` painted at `alpha` over `bottom`, blended in sRGB as the screen does.
    private func blend(_ top: UInt32, _ alpha: Double, over bottom: UInt32) -> RGB {
        let t = rgb(top), b = rgb(bottom)
        return (t.r * alpha + b.r * (1 - alpha), t.g * alpha + b.g * (1 - alpha), t.b * alpha + b.b * (1 - alpha))
    }

    private func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private func contrast(_ a: RGB, _ b: RGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test func theFormulaIsWCAGs() {
        #expect(abs(contrast(rgb(0xFFFFFF), rgb(0x000000)) - 21) < 1e-9)
        #expect(abs(contrast(rgb(0x777777), rgb(0xFFFFFF)) - 4.48) < 0.01)
    }

    @Test func textReadsOnEverySurface() {
        for theme in Self.themes {
            let text: [(String, UInt32)] = [
                ("primary", theme.textPrimary), ("secondary", theme.textSecondary),
                ("accent", theme.accent), ("warning", theme.warning)
            ] + Verdict.allCases.map { ($0.rawValue, theme.verdict($0)) }
            for (name, color) in text {
                for (surface, background) in [("panel", theme.panel), ("window", theme.window)] {
                    let ratio = contrast(rgb(color), rgb(background))
                    #expect(ratio >= Self.minimum, "\(name) on \(surface), dark \(theme.isDark): \(ratio)")
                }
            }
        }
    }

    // A badge is a word on a wash of its own colour.
    @Test func badgesReadOnTheirOwnWash() {
        for theme in Self.themes {
            for color in [theme.accent, theme.warning] {
                for background in [theme.panel, theme.window] {
                    let ratio = contrast(rgb(color), blend(color, ThemePalette.badgeOpacity, over: background))
                    #expect(ratio >= Self.minimum, "badge, dark \(theme.isDark): \(ratio)")
                }
            }
        }
    }

    @Test func selectedRowsStayReadable() {
        for theme in Self.themes {
            let row = blend(theme.accent, theme.rowSelectedOpacity, over: theme.panel)
            #expect(contrast(rgb(theme.textPrimary), row) >= Self.minimum)
            #expect(contrast(rgb(theme.textSecondary), row) >= Self.minimum)
        }
    }

    @Test func whiteReadsOnFilledButtons() {
        for fill in [ThemePalette.accentFill, ThemePalette.warningFill] {
            #expect(contrast(rgb(0xFFFFFF), rgb(fill)) >= Self.minimum)
        }
    }

    // The dark theme shows a verdict in the very tint the maps paint.
    @Test func darkVerdictsAreTheMapsOwnTints() {
        for verdict in Verdict.allCases {
            let shown = rgb(ThemePalette(isDark: true).verdict(verdict)), tint = verdict.tint
            #expect(abs(shown.r - Double(tint.x)) < 0.003 && abs(shown.g - Double(tint.y)) < 0.003
                    && abs(shown.b - Double(tint.z)) < 0.003)
        }
        #expect(Set(Verdict.allCases.map(\.symbol)).count == Verdict.allCases.count)
    }
}

import Foundation

extension Int64 {
    /// The nearest representable value, where `Int64(_: Double)` traps: figures
    /// read from another tool's output can be anything, "nan" included.
    init(clamping value: Double) {
        if value.isNaN {
            self = 0
        } else if value >= 0x1p63 {
            self = .max
        } else if value < -0x1p63 {
            self = .min
        } else {
            self = Int64(value)
        }
    }
}

enum Format {
    /// Localized decimal separator (thread-safe snapshot; formatting can run on
    /// the main actor or the headless CLI thread).
    private static let decimalSeparator = Locale.current.decimalSeparator ?? "."

    /// Human-readable byte size. **Base 1024 with honest IEC labels** (KiB/MiB/…),
    /// matching `du`/"On disk"; the separator is localized (A10, J9.5). Base-10 to
    /// match Finder exactly is a possible future toggle (see SPEC-03 §3.d).
    static func bytes(_ value: Int64) -> String {
        if value < 1024 { return "\(value) B" }
        let units = ["KiB", "MiB", "GiB", "TiB", "PiB"]
        var size = Double(value) / 1024
        var unit = 0
        // Every threshold is where the *printed* figure changes, not the exact
        // one: 1023.7 KiB would read "1024 KiB", and 99.97 "100.0".
        while size >= 1023.5 && unit < units.count - 1 {
            size /= 1024
            unit += 1
        }
        let mantissa: String
        if size >= 99.95 { mantissa = String(format: "%.0f", size) }
        else if size >= 9.995 { mantissa = String(format: "%.1f", size) }
        else { mantissa = String(format: "%.2f", size) }
        return "\(localized(mantissa)) \(units[unit])"
    }

    private static func localized(_ number: String) -> String {
        decimalSeparator == "." ? number : number.replacingOccurrences(of: ".", with: decimalSeparator)
    }

    /// Compact integer with thousands separators.
    static func count(_ value: Int64) -> String {
        countFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// A count with its noun, pluralised: "1 file", "1,204 files". Cheap, and
    /// it keeps "1 files here" out of an interface that is otherwise careful.
    static func plural(_ count: Int64, _ singular: String, _ plural: String? = nil) -> String {
        "\(self.count(count)) " + (count == 1 ? singular : (plural ?? singular + "s"))
    }

    /// Coarse relative age ("3w ago", "5mo ago").
    ///
    /// Coarse on purpose: it exists to separate a build from yesterday from one
    /// from last spring in a list of otherwise identical rows, not to date it.
    /// A fixed set of buckets also keeps the column from changing width as rows
    /// scroll past.
    static func age(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let day = 86_400.0
        switch seconds {
        case ..<(2 * 3600): return "just now"
        case ..<day: return "\(Int(seconds / 3600))h ago"
        case ..<(14 * day): return "\(Int(seconds / day))d ago"
        case ..<(60 * day): return "\(Int(seconds / (7 * day)))w ago"
        case ..<(730 * day): return "\(Int(seconds / (30 * day)))mo ago"
        default: return "\(Int(seconds / (365 * day)))y ago"
        }
    }

    /// A share in whole percents ("47%", "<1%", "100%") — never a decimal
    /// whose separator would disagree with the sizes beside it. `nil` when
    /// there is no whole to be a share of.
    static func share(_ part: Int64, of whole: Int64) -> String? {
        guard whole > 0 else { return nil }
        let pct = Double(part) / Double(whole) * 100
        if pct >= 99.5 { return "100%" }
        if pct < 0.5 { return "<1%" }
        return "\(Int(pct.rounded()))%"
    }

    /// Seconds with one decimal, separator localized like `bytes`.
    static func seconds(_ value: TimeInterval) -> String {
        localized(String(format: "%.1f s", value))
    }

    static func rate(_ value: Double) -> String {
        if value >= 999.5 {
            return localized(String(format: "%.1fk/s", value / 1000))
        }
        return String(format: "%.0f/s", value)
    }

    private static let countFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        return f
    }()
}

import Testing
import Foundation
@testable import SpaceMatters

/// The numbers are the product. What is pinned here is where a figure changes
/// shape: rounding after choosing the unit is how "1024 KiB" gets printed.
@Suite struct FormattingTests {

    @Test(arguments: [
        (0, "0 B"), (1023, "1023 B"), (1024, "1.00 KiB"),
        (10_234, "9.99 KiB"), (10_239, "10.0 KiB"), (102_399, "100 KiB"),
        (1_048_063, "1023 KiB"), (1_048_575, "1.00 MiB"), (1_048_576, "1.00 MiB"),
        (1_073_741_823, "1.00 GiB"),
    ] as [(Int64, String)])
    func sizesRollOverWhereTheyAreRounded(bytes: Int64, text: String) {
        let separator = Locale.current.decimalSeparator ?? "."
        #expect(Format.bytes(bytes) == text.replacingOccurrences(of: ".", with: separator))
    }

    @Test func ratesRollOverToo() {
        let separator = Locale.current.decimalSeparator ?? "."
        #expect(Format.rate(999.4) == "999/s")
        #expect(Format.rate(999.7) == "1\(separator)0k/s")
    }

    /// `Int64(_: Double)` traps on what another tool's output can contain.
    @Test func clampingNeverTraps() {
        #expect(Int64(clamping: Double.nan) == 0)
        #expect(Int64(clamping: Double.infinity) == .max)
        #expect(Int64(clamping: -Double.infinity) == .min)
        #expect(Int64(clamping: 0x1p63) == .max)
        #expect(Int64(clamping: 1234.9) == 1234)
    }
}

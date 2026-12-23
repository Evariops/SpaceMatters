import AppKit
import SwiftUI
import Testing
@testable import SpaceMatters

/// ⌘+, ⌘− and ⌘0: the steps they walk, and the list that has to follow the text.
@MainActor
@Suite struct InterfaceScaleTests {

    /// Defaults of its own for each test, gone with it.
    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let name = "interface-scale-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        body(defaults)
        defaults.removePersistentDomain(forName: name)
    }

    private func scale(_ defaults: UserDefaults) -> Double? {
        defaults.object(forKey: InterfaceScale.defaultsKey) as? Double
    }

    // MARK: Steps

    @Test func everyStepIsReachedFromItsNeighbours() {
        for (smaller, larger) in zip(InterfaceScale.steps, InterfaceScale.steps.dropFirst()) {
            #expect(InterfaceScale.larger(than: smaller) == larger)
            #expect(InterfaceScale.smaller(than: larger) == smaller)
        }
        #expect(InterfaceScale.larger(than: InterfaceScale.steps.last!) == nil)
        #expect(InterfaceScale.smaller(than: InterfaceScale.steps.first!) == nil)
        #expect(InterfaceScale.steps.contains(InterfaceScale.actualSize))
    }

    /// `defaults write` accepts anything, and nothing in the window could undo a zero.
    @Test func aStoredValueNoStepHasStillDrawsAWindow() {
        #expect(InterfaceScale.step(for: 0) == 0.8)
        #expect(InterfaceScale.step(for: -3) == 0.8)
        #expect(InterfaceScale.step(for: 40) == 1.5)
        #expect(InterfaceScale.step(for: 1.12) == 1.1)
        #expect(InterfaceScale.steps.contains(InterfaceScale.step(for: .nan)))
        #expect(InterfaceScale.steps.contains(InterfaceScale.step(for: .infinity)))
    }

    // MARK: Commands

    @Test func theCommandsStartFromActualSizeAndStopAtTheEnds() throws {
        try withDefaults { defaults in
            InterfaceScale.enlarge(defaults)
            #expect(scale(defaults) == 1.1)
            for _ in 0..<10 { InterfaceScale.enlarge(defaults) }
            #expect(scale(defaults) == 1.5)
            InterfaceScale.reset(defaults)
            #expect(scale(defaults) == 1)
            for _ in 0..<10 { InterfaceScale.shrink(defaults) }
            #expect(scale(defaults) == 0.8)
        }
    }

    @Test func aSizeStoredAsTextIsWalkedFromWhereItIsDrawn() throws {
        try withDefaults { defaults in
            defaults.set("1.25", forKey: InterfaceScale.defaultsKey)
            InterfaceScale.enlarge(defaults)
            #expect(scale(defaults) == 1.5)
        }
    }

    // MARK: Theme

    @Test func atActualSizeTheThemeDrawsTheDesign() {
        let theme = Theme(isDark: true)
        #expect(theme.font(12) == .system(size: 12, weight: .regular, design: .default))
        #expect(theme.scaled(66) == 66)
        #expect(theme.controlSize == .regular)
        #expect(OutlineRowView.rowHeight(theme) == 22)
        #expect(Theme(isDark: true, scale: 1.5).font(12, .bold) == .system(size: 18, weight: .bold, design: .default))
    }

    // MARK: Folder list

    /// Scans the shared fixture and hands over its list, "A" being an expandable row.
    private func withList(_ body: (ScanController, [ScanController.OutlineRow]) throws -> Void) async throws {
        let root = try NavigationTests.makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = ScanController()
        controller.scan(url: root)
        await NavigationTests.waitForScan(controller)
        try body(controller, controller.visibleRows())
    }

    @Test func aRowIsTallEnoughForItsTextAtEveryStep() async throws {
        try await withList { controller, rows in
            let row = try #require(rows.first)
            for step in InterfaceScale.steps {
                let theme = Theme(isDark: true, scale: step)
                let view = NSHostingView(rootView: OutlineRowView(
                    row: row, isSelected: true, isHovered: false, isDirty: true,
                    verdict: nil, controller: controller, theme: theme))
                #expect(view.fittingSize.height <= OutlineRowView.rowHeight(theme), "at \(step)")
            }
        }
    }

    /// The table finds the chevron by arithmetic, not by asking the row.
    @Test func theChevronIsClickableWhereItIsDrawnAtEveryStep() async throws {
        try await withList { controller, rows in
            let index = try #require(rows.firstIndex { $0.depth == 1 && $0.isExpandable })
            for step in InterfaceScale.steps {
                let theme = Theme(isDark: true, scale: step)
                let coordinator = DirectoryTable.Coordinator(
                    controller: controller, theme: theme, requestDelete: { _ in }, requestTrash: { _ in },
                    reportError: { _ in }, quickLook: { _ in })
                let table = MacDirTableView()
                coordinator.table = table
                coordinator.update(rows: rows)
                let start = 22 * step, end = 34 * step   // the design's 22…34, enlarged
                let hits = [start - 1, start + 1, end - 1, end + 1].map {
                    coordinator.handleChevronClick(row: index, pointX: $0)
                }
                #expect(hits == [false, true, true, false], "at \(step)")
            }
        }
    }

    // MARK: Window

    @Test func aWidenedWindowSlidesBackOnlyAsFarAsItMust() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        func x(_ minX: CGFloat, width: CGFloat) -> CGFloat {
            WindowKeptOnScreen.origin(of: CGRect(x: minX, y: 40, width: width, height: 600), within: screen).x
        }
        #expect(x(50, width: 1350) == 50)      // fits where it stands
        #expect(x(540, width: 1350) == 90)     // flush with the right edge
        #expect(x(200, width: 1600) == 0)      // wider than the screen: its left edge shows
        #expect(x(-300, width: 1350) == -300)  // already off to the left: not ours to move
    }
}

import AppKit
import SwiftUI

/// How large the interface is drawn: ⌘+, ⌘− and ⌘0, remembered across launches.
///
/// The factor travels in `Theme`, which every view already receives, and grows
/// the text itself. Magnifying the finished window would have been one modifier,
/// but SwiftUI then stretches text it has already rasterised: larger, and blurred.
enum InterfaceScale {
    static let defaultsKey = "interfaceScale"
    static let actualSize = 1.0
    /// The top step is the largest at which the analysis toolbar still fits the
    /// width of a 13-inch screen.
    static let steps: [Double] = [0.8, 0.9, 1, 1.1, 1.25, 1.5]

    /// The step a stored value stands for. Defaults can hold anything, and a
    /// zero there would draw an empty window with no way back.
    static func step(for stored: Double) -> Double {
        steps.min { abs($0 - stored) < abs($1 - stored) } ?? actualSize
    }

    /// The next step up, or nil at the largest.
    static func larger(than current: Double) -> Double? {
        let current = step(for: current)
        return steps.first { $0 > current }
    }

    /// The next step down, or nil at the smallest.
    static func smaller(than current: Double) -> Double? {
        let current = step(for: current)
        return steps.last { $0 < current }
    }

    // MARK: Commands
    //
    // They read the stored value when they run. A menu refreshes on its own
    // schedule, and one working from what it last displayed swallows a press.

    static func enlarge(_ defaults: UserDefaults = .standard) {
        if let step = larger(than: stored(in: defaults)) { defaults.set(step, forKey: defaultsKey) }
    }
    static func shrink(_ defaults: UserDefaults = .standard) {
        if let step = smaller(than: stored(in: defaults)) { defaults.set(step, forKey: defaultsKey) }
    }
    static func reset(_ defaults: UserDefaults = .standard) {
        defaults.set(actualSize, forKey: defaultsKey)
    }
    /// Read as `@AppStorage` reads it for the window, text included: a plain
    /// `defaults write … interfaceScale 1.25` stores a string.
    private static func stored(in defaults: UserDefaults) -> Double {
        defaults.object(forKey: defaultsKey) == nil ? actualSize : defaults.double(forKey: defaultsKey)
    }
}

/// The View menu's size commands. Not called "zoom": in this app that word is
/// taken by moving through the map (⌘↑, "Zoom In" on a folder). Never greyed out,
/// for the reason above: a stale grey would refuse the shortcut too.
struct InterfaceScaleCommands: Commands {
    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button("Increase Interface Size") { InterfaceScale.enlarge() }
                .keyboardShortcut("+", modifiers: .command)
            Button("Decrease Interface Size") { InterfaceScale.shrink() }
                .keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { InterfaceScale.reset() }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
        }
    }
}

/// ⌘= for ⌘+. The two share a key on most layouts, with "+" on its shifted side,
/// and nobody holds Shift to enlarge. A menu item carries only one shortcut.
struct InterfaceScaleKeyAlias: View {
    var body: some View {
        Button("") { InterfaceScale.enlarge() }
            .keyboardShortcut("=", modifiers: .command)
            .opacity(0).frame(width: 0, height: 0)
            .accessibilityHidden(true)   // a shortcut carrier, not a control
    }
}

/// A larger interface can need a wider window, and AppKit widens to the right,
/// past the edge of the screen if that is where the window stood. This slides it
/// back, and only then: a window left half off screen on purpose stays there.
struct WindowKeptOnScreen: NSViewRepresentable {
    let scale: CGFloat

    final class Coordinator { var scale: CGFloat; init(scale: CGFloat) { self.scale = scale } }
    func makeCoordinator() -> Coordinator { Coordinator(scale: scale) }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.scale != scale else { return }
        context.coordinator.scale = scale
        guard let widthBefore = view.window?.frame.width else { return }
        // The window takes its new minimum once this update is over.
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window, let screen = window.screen, window.frame.width > widthBefore else { return }
            window.setFrameOrigin(Self.origin(of: window.frame, within: screen.visibleFrame))
        }
    }

    static func origin(of frame: CGRect, within visible: CGRect) -> CGPoint {
        CGPoint(x: min(frame.minX, max(visible.minX, visible.maxX - frame.width)), y: frame.minY)
    }
}

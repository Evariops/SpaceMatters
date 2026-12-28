import SwiftUI
import AppKit

/// Entry point: route to what the command line asks for, otherwise launch the
/// SwiftUI app.
@main
enum Entry {
    static func main() {
        // Everything but the window exits with a real status code (0 ok, 1
        // failure, 2 usage) so scripts can tell a broken run from a clean one.
        switch CommandLineRoute(arguments: Array(CommandLine.arguments.dropFirst())) {
        case .window: SpaceMattersApp.main()
        case .help: print(CommandLineRoute.usage)
        case .version: print("SpaceMatters \(MCPServer.serverVersion)")
        case .misuse(let problem):
            FileHandle.standardError.write(Data("error: \(problem)\n\n\(CommandLineRoute.usage)\n".utf8))
            exit(2)
        case .volumes: HeadlessScan.listVolumes()
        case .containers: exit(HeadlessScan.runContainers())
        case .kubernetes(let context): exit(HeadlessScan.runK8s(context: context))
        case .vmScan(let runtime, let scope): exit(HeadlessScan.runVM(runtime: runtime, scope: scope))
        case .mcp(let root): exit(MCPRelay.run(rootPath: root))
        case .terminal(let path): exit(TUI.run(path: path))
        case .briefing(let path, let maxNodes): exit(HeadlessScan.runBriefing(path: path, maxNodes: maxNodes))
        case .scan(let paths): exit(HeadlessScan.run(paths: paths))
        }
    }
}

/// What a command line asks for. A value, so that "a mistyped flag is an error"
/// can be tested: the window opening instead is how someone concludes the flag
/// worked.
enum CommandLineRoute: Equatable {
    case window
    case help, version
    case misuse(String)
    case volumes, containers
    case kubernetes(context: String?)
    case vmScan(runtime: String, scope: String)
    case mcp(root: String)
    /// No path means the home menu — disks, machines, clusters and the cleanup
    /// pass, as the window's splash offers. A path skips straight to browsing it.
    case terminal(path: String?)
    case briefing(path: String, maxNodes: Int)
    case scan(paths: [String])

    static let usage = """
    usage: SpaceMatters                                  open the window
           SpaceMatters --tui [path]                     the app in this terminal
           SpaceMatters --scan <path> [more paths ...]   totals of one or more folders
           SpaceMatters --briefing <path> [max-nodes]    the briefing for an assistant
           SpaceMatters --volumes                        the mounted disks
           SpaceMatters --containers                     what the container engine holds
           SpaceMatters --k8s [context]                  the volumes of a Kubernetes cluster
           SpaceMatters --vm-scan <podman|colima> [full|containers]
           SpaceMatters --mcp [path]                     serve an assistant over stdio
           SpaceMatters --version | --help
    """

    init(arguments: [String]) {
        var rest = arguments[...]
        // What macOS, Xcode and SwiftUI add when they launch the app: settings
        // for the frameworks (`-NSDocumentRevisionsDebugMode YES`), not for us.
        while let first = rest.first, Self.isForTheSystem(first) {
            rest.removeFirst()
            if let value = rest.first, !value.hasPrefix("-") { rest.removeFirst() }
        }
        guard let command = rest.popFirst() else { self = .window; return }
        let operands = Array(rest)
        if operands.contains(where: { $0 == "--help" || $0 == "-h" }) { self = .help; return }
        self = Self.route(command, operands)
    }

    private static func isForTheSystem(_ argument: String) -> Bool {
        ["-NS", "-Apple", "-psn_", "-com.apple.", "-_"].contains { argument.hasPrefix($0) }
    }

    private static func route(_ command: String, _ operands: [String]) -> CommandLineRoute {
        func isWord(_ index: Int) -> Bool { operands.indices.contains(index) && !operands[index].hasPrefix("-") }
        func bare(_ route: CommandLineRoute) -> CommandLineRoute {
            operands.isEmpty ? route : .misuse("\(command) takes no argument")
        }
        switch command {
        case "--help", "-h": return .help
        case "--version": return bare(.version)
        case "--volumes": return bare(.volumes)
        case "--containers": return bare(.containers)
        case "--k8s":
            guard operands.isEmpty || operands.count == 1 && isWord(0) else { return .misuse("--k8s takes one context") }
            return .kubernetes(context: operands.first)
        case "--vm-scan":
            guard (1...2).contains(operands.count), isWord(0) else { return .misuse("--vm-scan needs a runtime") }
            let scope = operands.count > 1 ? operands[1].lowercased() : "full"
            guard ["full", "containers"].contains(scope) else {
                return .misuse("--vm-scan scans \"full\" or \"containers\", not \"\(operands[1])\"")
            }
            return .vmScan(runtime: operands[0], scope: scope)
        case "--mcp":
            // Lenient: its arguments come from an installed config, not from a
            // keyboard. Defaults to the home directory: it holds the bytes a
            // user can act on, and scanning "/" would spend the session's first
            // minute on system files nobody is allowed to delete anyway.
            return .mcp(root: isWord(0) ? operands[0] : NSHomeDirectory())
        case "--tui":
            guard operands.isEmpty || operands.count == 1 && isWord(0) else { return .misuse("--tui takes one path") }
            return .terminal(path: operands.first)
        case "--briefing":
            guard (1...2).contains(operands.count) else { return .misuse("--briefing needs a path") }
            guard operands.count > 1 else { return .briefing(path: operands[0], maxNodes: 300) }
            guard let maxNodes = Int(operands[1]), maxNodes > 0 else {
                return .misuse("\"\(operands[1])\" is not a number of nodes")
            }
            return .briefing(path: operands[0], maxNodes: maxNodes)
        case "--scan":
            return operands.isEmpty ? .misuse("--scan needs a path") : .scan(paths: operands)
        default:
            return .misuse("unknown argument \"\(command)\"")
        }
    }
}

struct SpaceMattersApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var app = AppModel()
    @StateObject private var updater = UpdaterModel()

    var body: some Scene {
        WindowGroup {
            ContentView(app: app)
                .onAppear { appDelegate.app = app }
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Folder…") { app.openFolder() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesCommand(updater: updater)
            }
            CommandGroup(after: .pasteboard) {
                Button("Copy LLM Briefing") { Task { await app.copyBriefing() } }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!app.canCopyBriefing)
                Button(app.filesystem.verdictCount > 0
                       ? "Clear \(app.filesystem.verdictCount) LLM Verdicts"
                       : "Clear LLM Verdicts") { app.filesystem.clearVerdicts() }
                    .disabled(app.filesystem.verdictCount == 0)
            }
            CommandGroup(before: .toolbar) {
                // Never greyed out, like the sizes below: both check for
                // themselves whether there is anything to do.
                Button(app.refreshTitle) { app.refresh() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Home") { app.goHome() }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Divider()
            }
            InterfaceScaleCommands()
            // Never greyed out either: both check whether there is anywhere to go.
            CommandMenu("Go") {
                Button("Back") { if app.route == .filesystem { app.filesystem.goBack() } }
                    .keyboardShortcut("[", modifiers: .command)
                Button("Zoom Out") { if app.route == .filesystem { app.filesystem.zoomOut() } }
                    .keyboardShortcut(.upArrow, modifiers: .command)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the window: quitting asks it what is still being deleted.
    weak var app: AppModel?
    /// The question is on screen, or was answered and the removal is winding up.
    private var isQuitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Only the GUI claims the MCP rendezvous socket (SPEC-14 §3.5).
        MCPBridge.shared.enable()

        // `NSToolTipManager` waits a second or more by default, which is fine
        // for a hint and far too slow for a toolbar where the tooltip *is* the
        // documentation. Put in the registration domain, the lowest-priority
        // one, so anybody who has set `NSInitialToolTipDelay` themselves — or
        // globally — still overrides this.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 300])

        // The first map would otherwise wait for its shader to compile, at the very
        // moment a scan starts filling it.
        Task.detached(priority: .utility) {
            TreemapMetalRenderer.prepare()
            SunburstMetalRenderer.prepare()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Leave no socket file behind: a stale one makes the next `--mcp` try to
        // connect to nothing before falling back, and clutters the support dir.
        MCPBridge.shared.stop()
    }

    /// Closing the last window quits, so it goes through the question below too.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// A removal runs in this process: quitting cuts it off where it stands, and
    /// leaves a vendor's cleaner without anyone to report to. Ask first, whatever
    /// screen it was started from.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app, let underWay = app.deletionUnderWay else { return .terminateNow }
        guard !isQuitting else { return .terminateCancel }
        isQuitting = true

        let question = NSAlert()
        question.alertStyle = .warning
        question.messageText = "Quit while something is being deleted?"
        question.informativeText = underWay + " Quitting stops it there: what is already gone stays gone, "
            + "and the rest stays in place."
        question.addButton(withTitle: "Keep Going") // the first one answers Return
        question.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
        guard question.runModal() == .alertSecondButtonReturn else {
            isQuitting = false
            bringWindowBack(sender)
            return .terminateCancel
        }
        // It may have ended while the question was on screen.
        guard app.deletionUnderWay != nil else { return .terminateNow }
        Task { @MainActor in
            await app.windUp()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// When it was closing the window that asked, the window is gone by now, and
    /// what goes on would have nothing to show itself in. Opening the app again
    /// brings one back, as a click in the Dock does.
    private func bringWindowBack(_ application: NSApplication) {
        guard !application.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return }
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                           configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }
}

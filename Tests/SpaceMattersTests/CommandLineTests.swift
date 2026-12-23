import Testing
import Foundation
@testable import SpaceMatters

/// The command line: what opens the window, what is an error, and what a script
/// can tell from the exit code.
@Suite struct CommandLineTests {

    private func route(_ arguments: String...) -> CommandLineRoute { CommandLineRoute(arguments: arguments) }

    private func isMisuse(_ route: CommandLineRoute) -> Bool {
        if case .misuse = route { return true }
        return false
    }

    @Test func theWindowOpensForWhatTheSystemPasses() {
        #expect(route() == .window)
        #expect(route("-psn_0_1234567") == .window)
        #expect(route("-NSDocumentRevisionsDebugMode", "YES") == .window)
        #expect(route("-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR") == .window)
        #expect(route("-ApplePersistenceIgnoreState", "YES", "-com.apple.CoreData.SQLDebug", "1") == .window)
        #expect(route("-NSTreatUnknownArgumentsAsOpen", "NO", "--tui", "/tmp") == .terminal(path: "/tmp"))
    }

    @Test func anUnknownArgumentIsAnErrorNotAWindow() {
        #expect(route("--tiu") == .misuse("unknown argument \"--tiu\""))
        #expect(isMisuse(route("/tmp")))
        #expect(isMisuse(route("-x")))
        #expect(CommandLineRoute.usage.contains("--tui"))
    }

    @Test func helpAndVersionAreAnswered() {
        #expect(route("--help") == .help)
        #expect(route("-h") == .help)
        #expect(route("--scan", "--help") == .help)
        #expect(route("--version") == .version)
    }

    @Test func modesTakeTheirArguments() {
        #expect(route("--tui") == .terminal(path: nil))
        #expect(route("--tui", "/tmp") == .terminal(path: "/tmp"))
        #expect(route("--scan", "/a", "/b") == .scan(paths: ["/a", "/b"]))
        #expect(route("--briefing", "/a") == .briefing(path: "/a", maxNodes: 300))
        #expect(route("--briefing", "/a", "50") == .briefing(path: "/a", maxNodes: 50))
        #expect(route("--k8s") == .kubernetes(context: nil))
        #expect(route("--k8s", "dev") == .kubernetes(context: "dev"))
        #expect(route("--vm-scan", "podman") == .vmScan(runtime: "podman", scope: "full"))
        #expect(route("--vm-scan", "colima", "containers") == .vmScan(runtime: "colima", scope: "containers"))
        #expect(route("--volumes") == .volumes)
        #expect(route("--containers") == .containers)
    }

    @Test func argumentsThatMakeNoSenseAreErrors() {
        #expect(isMisuse(route("--scan")))
        #expect(isMisuse(route("--briefing")))
        #expect(isMisuse(route("--briefing", "/a", "0")))
        #expect(isMisuse(route("--briefing", "/a", "lots")))
        #expect(isMisuse(route("--tui", "/a", "/b")))
        #expect(isMisuse(route("--tui", "--ascii")))
        #expect(isMisuse(route("--vm-scan")))
        #expect(isMisuse(route("--vm-scan", "podman", "everything")))
        #expect(isMisuse(route("--volumes", "/a")))
    }

    /// Its arguments come from a config written by an older version.
    @Test func theServerStaysLenient() {
        #expect(route("--mcp") == .mcp(root: NSHomeDirectory()))
        #expect(route("--mcp", "/tmp") == .mcp(root: "/tmp"))
        #expect(route("--mcp", "--verbose") == .mcp(root: NSHomeDirectory()))
    }

    // MARK: Exit codes

    private func makeFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sm-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: root.appendingPathComponent("a.bin"))
        return root
    }

    @Test func onlyAFolderCanBeScanned() throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.bin").path
        let missing = root.appendingPathComponent("nothing\u{1B}[2J").path

        #expect(HeadlessScan.problem(withRoot: root.path) == nil)
        #expect(HeadlessScan.problem(withRoot: file) == "not a folder: \(file)")
        #expect(HeadlessScan.problem(withRoot: missing)?.hasSuffix("nothing\\u{1B}[2J") == true)

        #expect(HeadlessScan.run(paths: [root.path]) == 0)
        #expect(HeadlessScan.run(paths: [file]) == 1)
        #expect(HeadlessScan.run(paths: [root.path, missing]) == 1)
        #expect(HeadlessScan.runBriefing(path: root.path, maxNodes: 10) == 0)
        #expect(HeadlessScan.runBriefing(path: file, maxNodes: 10) == 1)
    }

    /// Its totals are zeros because nothing was read, not because it is empty.
    @Test(.enabled(if: geteuid() != 0, "root can read everything"))
    func aFolderThatWillNotOpenIsAFailure() throws {
        let root = try makeFixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        #expect(HeadlessScan.run(paths: [root.path]) == 1)
        #expect(HeadlessScan.runBriefing(path: root.path, maxNodes: 10) == 1)
    }
}

import Foundation

enum VMRuntime: String {
    case podman = "Podman"
    case colima = "Colima"
}

enum VMScope: String {
    case full        // entire VM filesystem
    case containers  // container/image storage only
}

/// A detected Podman machine / Colima profile.
struct VMMachine: Identifiable {
    let runtime: VMRuntime
    let name: String
    let running: Bool
    let diskBytes: Int64
    let executable: String
    var id: String { "\(runtime.rawValue):\(name)" }
}

/// What a search turned up, and what kept it from looking further. A tool that is
/// simply not there is not a problem; one that hangs is.
struct Found<Item> {
    var items: [Item] = []
    var problems: [String] = []
}
extension Found: Sendable where Item: Sendable {}

enum VMProbe {
    /// Locate a CLI even under the trimmed PATH a GUI .app inherits.
    static func locate(_ name: String) -> String? {
        var dirs = ProcessRunner.toolFolders()
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        let fm = FileManager.default
        for dir in dirs where fm.isExecutableFile(atPath: dir + "/" + name) {
            return dir + "/" + name
        }
        return nil
    }

    /// Shortens every deadline below, for a test that has a silent tool to wait
    /// out. A task inherits it from whoever starts it.
    @TaskLocal static var longestWait: TimeInterval = .infinity

    /// What a tool answered, or why it did not (`ToolFailure`). Cancelling the
    /// task ends the tool.
    static func ask(_ executable: String, _ args: [String], timeout: TimeInterval = 20) async throws -> String {
        let timeout = min(timeout, longestWait)
        let result = await ProcessRunner.run(executable, args, timeout: timeout)
        try Task.checkCancellation()
        return try result.answer(from: executable, within: timeout)
    }

    /// What went wrong, for a person to read.
    static func reason(_ error: Error) -> String {
        (error as? ToolFailure)?.message ?? (error is CancellationError ? "stopped" : error.localizedDescription)
    }

    /// Installed Podman machines and Colima profiles with their state. The two
    /// runtimes are asked together: one that hangs only delays itself.
    static func detect(podman: String? = locate("podman"), colima: String? = locate("colima")) async -> Found<VMMachine> {
        async let podmans = look(podman) { try await podmanMachines($0) }
        async let colimas = look(colima) { try await colimaProfiles($0) }
        let (first, second) = await (podmans, colimas)
        return Found(items: first.items + second.items, problems: first.problems + second.problems)
    }

    /// Run a search with an installed tool; nothing to find without it.
    static func look<Item>(_ tool: String?, _ search: (String) async throws -> [Item]) async -> Found<Item> {
        guard let tool else { return Found() }
        do {
            return Found(items: try await search(tool))
        } catch is CancellationError {
            return Found()
        } catch {
            return Found(problems: [reason(error)])
        }
    }

    static func podmanMachines(_ podman: String) async throws -> [VMMachine] {
        let json = try await ask(podman, ["machine", "list", "--format", "json"])
        guard let machines = ContainerQueries.parseRows(json) else { throw unreadable(podman, json) }
        return machines.map { m in
            VMMachine(runtime: .podman, name: m["Name"] as? String ?? "default",
                      running: (m["Running"] as? Bool) ?? false,
                      diskBytes: Int64((m["DiskSize"] as? String) ?? "") ?? ((m["DiskSize"] as? NSNumber)?.int64Value ?? 0),
                      executable: podman)
        }
    }

    private static func colimaProfiles(_ colima: String) async throws -> [VMMachine] {
        // colima emits one JSON object per line (JSONL), and nothing at all when
        // there is no profile.
        (ContainerQueries.parseRows(try await ask(colima, ["list", "--json"])) ?? []).map { m in
            VMMachine(runtime: .colima, name: m["name"] as? String ?? "default",
                      running: (m["status"] as? String ?? "").lowercased() == "running",
                      diskBytes: (m["disk"] as? NSNumber)?.int64Value ?? 0, executable: colima)
        }
    }

    /// The tool answered, but not in a form this app knows — an older version,
    /// most often.
    static func unreadable(_ executable: String, _ answer: String) -> ToolFailure {
        let tool = (executable as NSString).lastPathComponent
        let sample = answer.split(whereSeparator: \.isNewline).first.map { " (“\($0.prefix(60))”)" } ?? ""
        return ToolFailure(message: answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                           ? "\(tool) answered nothing at all"
                           : "\(tool) gave an answer SpaceMatters cannot read\(sample)")
    }

    /// Where container/image storage lives inside the VM (resolved dynamically;
    /// rootless Podman keeps it under the user's home). Throws when Podman does not
    /// say: a guess would show a full machine as an empty one.
    static func containerStoragePath(for machine: VMMachine, timeout: TimeInterval = 20) async throws -> String {
        guard machine.runtime == .podman else { return "/var/lib/docker" }
        let root = try await ProcessRunner
            .run(machine.executable, ["info", "--format", "{{.Store.GraphRoot}}"], timeout: timeout)
            .answer(from: machine.executable, within: timeout)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard root.hasPrefix("/") else { throw ToolFailure(message: "podman gave no path") }
        return root
    }

    struct ScanCommand: Sendable {
        let executable: String
        let arguments: [String]
        let rootPath: String
    }

    /// Build the streamed-`find` command for a VM scan (`RemoteFind`). May run the
    /// runtime's CLI to locate the container storage, for up to twenty seconds.
    static func scanCommand(machine: VMMachine, scope: VMScope) async throws -> ScanCommand {
        let rootPath = scope == .full ? "/" : try await containerStoragePath(for: machine)
        let remote = RemoteFind.command(rootPath: rootPath, sudo: true) // shared find spec (SPEC-06)
        let arguments = switch machine.runtime {
        case .podman: ["machine", "ssh", machine.name, remote]
        case .colima: ["ssh", "--profile", machine.name, "--", "sh", "-c", remote]
        }
        return ScanCommand(executable: machine.executable, arguments: arguments, rootPath: rootPath)
    }
}

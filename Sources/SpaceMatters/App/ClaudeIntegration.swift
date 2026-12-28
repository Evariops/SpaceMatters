import Foundation
import AppKit

/// One-click setup for the Claude integration — SPEC-14 phase 4.
///
/// Two halves that are useless apart: the MCP server is the data, the skill is
/// the method (procedure, how to read the numbers, and the directory knowledge a
/// model cannot infer from bytes and dates).
///
/// Nothing is written before the user has read exactly what will be written.
/// Registration goes through `claude mcp add` rather than editing the CLI's own
/// config file: that file is the CLI's business, its shape can change, and a
/// GUI app rewriting it is how someone loses their MCP setup.
///
/// Not tied to the main actor: `apply` waits for the CLI, which can take as long
/// as it likes, and `isRegistered` reads a file that can weigh megabytes.
enum ClaudeIntegration {

    static let serverName = "spacematters"

    struct Plan {
        /// `nil` when the CLI could not be found — the skill can still be
        /// installed and the command still shown for the user to run themselves.
        var cliPath: String?
        var skillSource: URL?
        var skillDestination: URL
        var skillAlreadyInstalled: Bool
        /// The installed skill differs from the one in this build.
        ///
        /// Treating "the directory exists" as "the skill is current" is how a
        /// correction shipped in the app never reaches the assistant reading
        /// it: the install runs once, and every later version of the guidance
        /// stays in the bundle. The failure is silent and it is the worst kind
        /// — the model keeps answering confidently from advice we already knew
        /// was wrong.
        var skillOutdated: Bool
        /// What sits at the destination never came from this app. "space" is an
        /// ordinary name for a skill, and the folder belongs to the user.
        var skillIsForeign = false
        var executablePath: String

        /// Whether applying this plan writes the skill at all.
        var writesSkill: Bool { skillSource != nil && (!skillAlreadyInstalled || skillOutdated) }

        var registerCommand: String {
            "claude mcp add -s user \(serverName) -- \"\(executablePath)\" --mcp"
        }
    }

    /// GUI apps inherit a minimal `PATH`, so `claude` is looked for where it
    /// actually installs rather than resolved through the shell.
    private static let cliCandidates = [
        NSHomeDirectory() + "/.local/bin/claude",
        NSHomeDirectory() + "/.claude/local/claude",
        "/opt/homebrew/bin/claude",
        "/usr/local/bin/claude",
    ]

    static func plan() -> Plan {
        let destination = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/skills/space")
        let source = Bundle.main.url(forResource: "space", withExtension: nil,
                                     subdirectory: "skills")
        let installed = FileManager.default.fileExists(atPath: destination.path)
        return Plan(
            cliPath: cliCandidates.first { FileManager.default.isExecutableFile(atPath: $0) },
            skillSource: source,
            skillDestination: destination,
            skillAlreadyInstalled: installed,
            skillOutdated: installed && source.map {
                !treesMatch($0, destination)
            } ?? false,
            skillIsForeign: installed && !isOurs(destination),
            executablePath: Bundle.main.executablePath ?? CommandLine.arguments[0])
    }

    /// Whether two skill directories hold the same files with the same bytes.
    ///
    /// A content comparison rather than a version number, because the thing that
    /// matters is whether the assistant is reading what this build says — and
    /// because it also catches a hand-edited copy, which is a reason to ask
    /// before overwriting rather than a reason to overwrite. The tree is a
    /// handful of small Markdown files, so reading it whole costs nothing.
    /// Anything unreadable counts as a mismatch: fail towards offering the
    /// update, never towards silently keeping stale guidance.
    static func treesMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        func files(_ root: URL) -> [String: Data]? {
            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return nil }
            var out: [String: Data] = [:]
            for case let url as URL in walker {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                else { continue }
                // Finder metadata is not content and must not force an update.
                if url.lastPathComponent == ".DS_Store" { continue }
                guard let data = try? Data(contentsOf: url) else { return nil }
                out[url.path.replacingOccurrences(of: root.path, with: "")] = data
            }
            return out
        }
        guard let left = files(lhs), let right = files(rhs) else { return false }
        return left == right
    }

    /// Whether an installed skill is one of our versions, however old: each has
    /// named the server it works with.
    static func isOurs(_ skill: URL) -> Bool {
        guard let text = try? String(contentsOf: skill.appendingPathComponent("SKILL.md"), encoding: .utf8)
        else { return false }
        return text.lowercased().contains(serverName)
    }

    /// Is the server registered at user scope?
    ///
    /// Read from the config rather than asked of `claude mcp list`: that command
    /// *health-checks every server the user has*, including remote ones over the
    /// network, which took seconds of spinner to answer a question about one
    /// local entry. Reading is also safe in a way writing is not — registration
    /// still goes through the CLI, because that is the half that must survive a
    /// format change.
    static func isRegistered() -> Bool {
        let path = NSHomeDirectory() + "/.claude.json"
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any] else { return false }
        return servers[serverName] != nil
    }

    // MARK: Doing it

    enum Registration: Equatable {
        case added
        /// Already there: adding it again is an error for the CLI.
        case alreadyThere
        /// No CLI to ask: the command is shown for the user to run.
        case leftToUser
    }

    enum Outcome: Equatable {
        case done(Registration)
        case failed(String)
    }

    /// Blocking: call it on a thread of its own (`AssistantSetup`). The last two parameters exist for
    /// tests, which must touch neither the user's config nor their Trash.
    static func apply(
        _ plan: Plan,
        isRegistered: () -> Bool = { ClaudeIntegration.isRegistered() },
        discard: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) -> Outcome {
        if plan.writesSkill, let source = plan.skillSource {
            do {
                try installSkill(from: source, to: plan.skillDestination, discard: discard)
            } catch {
                return .failed("Could not install the skill: \(error.localizedDescription)")
            }
        }

        if isRegistered() { return .done(.alreadyThere) }
        guard let cli = plan.cliPath else { return .done(.leftToUser) }
        let result = ProcessRunner.runSync(
            cli, ["mcp", "add", "-s", "user", serverName, "--", plan.executablePath, "--mcp"],
            timeout: 30)
        guard result.exitCode == 0 else {
            // Report what the CLI actually said — an "already exists" is a very
            // different problem from a broken install, and guessing which would
            // send the user down the wrong path.
            let detail = [result.stderrString, result.stdoutString]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "exit code \(result.exitCode)"
            return .failed("The skill is installed, but registering the server failed:\n\n\(detail)"
                + "\n\nRun this yourself to see more:\n    \(plan.registerCommand)")
        }
        return .done(.added)
    }

    /// Copy beside, then swap: a copy that fails half-way (disk full, a volume
    /// that goes away) leaves the installed skill as it was. What it replaces is
    /// handed to `discard`, never erased — it may be hand-edited, or not ours.
    private static func installSkill(from source: URL, to destination: URL,
                                     discard: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staged = parent.appendingPathComponent(".\(destination.lastPathComponent)-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: source, to: staged)
            // Not `fileExists`, which follows links: one that leads nowhere
            // would still be in the way.
            if (try? fm.attributesOfItem(atPath: destination.path)) != nil { try discard(destination) }
            try fm.moveItem(at: staged, to: destination)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }
}

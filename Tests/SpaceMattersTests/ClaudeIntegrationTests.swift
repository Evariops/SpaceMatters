import Testing
import Foundation
@testable import SpaceMatters

/// SPEC-14 phase 4 — the setup dialog's command. The dialog shows this string
/// and `apply` runs its arguments, so the two must not drift: a user who copies
/// the displayed command must get exactly what the button would have done.
@Suite struct ClaudeIntegrationTests {

    private func plan(executable: String) -> ClaudeIntegration.Plan {
        ClaudeIntegration.Plan(
            cliPath: nil,
            skillSource: nil,
            skillDestination: URL(fileURLWithPath: "/tmp/skills/space"),
            skillAlreadyInstalled: false,
            skillOutdated: false,
            executablePath: executable)
    }

    /// A skill installed once and never refreshed is how a correction shipped
    /// in the app fails to reach the assistant reading it — the failure this
    /// comparison exists to catch, and one that already happened.
    @Test func aDivergedSkillTreeIsDetected() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("skill-\(UUID().uuidString)")
        let shipped = base.appendingPathComponent("bundle/space")
        let installed = base.appendingPathComponent("home/space")
        for dir in [shipped, installed] {
            try fm.createDirectory(at: dir.appendingPathComponent("references"),
                                   withIntermediateDirectories: true)
            try "procedure".write(to: dir.appendingPathComponent("SKILL.md"),
                                  atomically: true, encoding: .utf8)
            try "podman never shrinks".write(
                to: dir.appendingPathComponent("references/directories.md"),
                atomically: true, encoding: .utf8)
        }
        defer { try? fm.removeItem(at: base) }

        #expect(ClaudeIntegration.treesMatch(shipped, installed))

        // The app ships a correction; the installed copy still says the old
        // thing. That is exactly the drift that must be visible.
        try "podman trims on a weekly timer".write(
            to: shipped.appendingPathComponent("references/directories.md"),
            atomically: true, encoding: .utf8)
        #expect(!ClaudeIntegration.treesMatch(shipped, installed))

        // A file present on one side only counts as drift too.
        try "podman never shrinks".write(
            to: installed.appendingPathComponent("references/directories.md"),
            atomically: true, encoding: .utf8)
        try "extra".write(to: shipped.appendingPathComponent("references/new.md"),
                          atomically: true, encoding: .utf8)
        #expect(!ClaudeIntegration.treesMatch(shipped, installed))

        // A missing tree is drift, not a match — fail towards offering the update.
        #expect(!ClaudeIntegration.treesMatch(shipped, base.appendingPathComponent("absent")))
    }

    // MARK: Applying a plan

    /// A home with the shipped skill, a skills folder, and a stand-in for the
    /// CLI that logs what it is asked and refuses to add a server twice.
    private struct Sandbox {
        let base: URL
        var shipped: URL { base.appendingPathComponent("bundle/space") }
        var skill: URL { base.appendingPathComponent("home/skills/space") }
        var bin: URL { base.appendingPathComponent("trash") }
        var cli: URL { base.appendingPathComponent("claude") }
        var log: URL { base.appendingPathComponent("calls.log") }

        init() throws {
            let fm = FileManager.default
            base = fm.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString)")
            try fm.createDirectory(at: shipped, withIntermediateDirectories: true)
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try "SpaceMatters v2".write(to: shipped.appendingPathComponent("SKILL.md"),
                                        atomically: true, encoding: .utf8)
            try "#!/bin/sh\necho \"$@\" >> '\(log.path)'\n".write(to: cli, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        }

        func install(_ text: String) throws {
            try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
            try text.write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }

        func plan(source: URL? = nil, installed: Bool, outdated: Bool) -> ClaudeIntegration.Plan {
            ClaudeIntegration.Plan(
                cliPath: cli.path, skillSource: source ?? shipped, skillDestination: skill,
                skillAlreadyInstalled: installed, skillOutdated: outdated,
                executablePath: "/Applications/SpaceMatters.app/Contents/MacOS/SpaceMatters")
        }

        func discard(_ url: URL) throws {
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
        }

        func text(_ url: URL) -> String? {
            try? String(contentsOf: url.appendingPathComponent("SKILL.md"), encoding: .utf8)
        }
        var calls: String? { try? String(contentsOf: log, encoding: .utf8) }
    }

    /// Updating the skill used to run `mcp add` again, which the CLI refuses for
    /// a server it already has: the update worked and was reported as a failure.
    @Test func updatingTheSkillDoesNotRegisterTwice() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.base) }
        try box.install("SpaceMatters v1, with notes of my own")

        let outcome = ClaudeIntegration.apply(
            box.plan(installed: true, outdated: true), isRegistered: { true }, discard: box.discard)

        #expect(outcome == .done(.alreadyThere))
        #expect(box.calls == nil)
        #expect(box.text(box.skill) == "SpaceMatters v2")
        // What it replaced can still be read.
        #expect(box.text(box.bin.appendingPathComponent("space")) == "SpaceMatters v1, with notes of my own")
    }

    @Test func aFirstSetUpInstallsAndRegisters() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.base) }

        let outcome = ClaudeIntegration.apply(
            box.plan(installed: false, outdated: false), isRegistered: { false }, discard: box.discard)

        #expect(outcome == .done(.added))
        #expect(box.text(box.skill) == "SpaceMatters v2")
        #expect(box.calls?.hasPrefix("mcp add -s user spacematters -- /Applications/") == true)
    }

    /// A copy that cannot complete must cost nothing: the installed skill was
    /// erased first, and lost when the copy then failed.
    @Test func aFailedCopyLeavesTheInstalledSkillAlone() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.base) }
        try box.install("SpaceMatters v1")

        let outcome = ClaudeIntegration.apply(
            box.plan(source: box.base.appendingPathComponent("nowhere"), installed: true, outdated: true),
            isRegistered: { true }, discard: box.discard)

        guard case .failed = outcome else { Issue.record("a missing source must be reported"); return }
        #expect(box.text(box.skill) == "SpaceMatters v1")
        let left = try FileManager.default.contentsOfDirectory(
            atPath: box.skill.deletingLastPathComponent().path)
        #expect(left == ["space"])
    }

    /// "space" is an ordinary name for a skill, and the folder is the user's.
    @Test func aSkillThatIsNotOursIsRecognised() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.base) }
        try box.install("---\nname: space\ndescription: Facts about the solar system\n---")
        #expect(!ClaudeIntegration.isOurs(box.skill))
        #expect(ClaudeIntegration.isOurs(box.shipped))
    }

    @Test func theCommandRegistersAtUserScope() {
        // The CLI defaults to `local`, which is per-directory. A disk analyser
        // has to answer from wherever the session happens to start.
        let command = plan(executable: "/Applications/SpaceMatters.app/Contents/MacOS/SpaceMatters")
            .registerCommand
        #expect(command.contains("mcp add -s user spacematters"))
        #expect(command.hasSuffix("--mcp"))
        // The separator matters: without it the CLI reads `--mcp` as its own flag.
        #expect(command.contains(" -- "))
    }

    @Test func executablePathsWithSpacesAreQuoted() {
        // "/Applications/My Apps/…" is ordinary, and an unquoted copy-pasted
        // command would register a server that can never start.
        let command = plan(executable: "/Applications/My Apps/SpaceMatters.app/Contents/MacOS/SpaceMatters")
            .registerCommand
        #expect(command.contains("\"/Applications/My Apps/SpaceMatters.app/Contents/MacOS/SpaceMatters\""))
    }

    @Test func theSkillShipsInsideTheRepo() throws {
        // The bundle build copies Packaging/skills into Resources; if the skill
        // moved or lost its frontmatter, setup would install something the CLI
        // silently ignores.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let skill = root.appendingPathComponent("Packaging/skills/space/SKILL.md")
        let text = try String(contentsOf: skill, encoding: .utf8)
        #expect(text.hasPrefix("---\nname: space\n"))
        #expect(text.contains("description:"))
        // The procedure the server's own instructions also state — they must agree.
        #expect(text.contains("overview"))
        #expect(text.contains("aged"))
        #expect(text.contains("annotate"))
        #expect(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Packaging/skills/space/references/directories.md").path))
    }
}

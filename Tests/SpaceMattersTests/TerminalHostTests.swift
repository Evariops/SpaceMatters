import Testing
import Foundation
@testable import SpaceMatters

/// The real `--tui` host over the real controllers, on folders made for the
/// test. Everything is deleted for good, inside a temporary directory: the
/// Trash and the journal of whoever runs the tests are never touched.
///
/// Not on the main actor, on purpose: neither is the frame loop, and the host is
/// what takes every call there. One at a time, each of those calls blocks a
/// thread while it waits its turn.
@Suite(.serialized) struct TerminalHostTests {

    @MainActor private final class Journal {
        var entries: [CleanupJournal.Entry] = []
    }

    private struct Session {
        let root: URL
        let host: AppTUIHost
        let journal: Journal
        var path: String { root.path }

        func exists(_ relative: String) -> Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path)
        }
    }

    /// root/{A/{a.bin, inner/deep.bin}, sibling/s.bin, top.bin}, scanned.
    private func open() async throws -> Session {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sm-tui-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("A/inner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("sibling"), withIntermediateDirectories: true)
        try Data(count: 40_000).write(to: root.appendingPathComponent("A/a.bin"))
        try Data(count: 9_000).write(to: root.appendingPathComponent("A/inner/deep.bin"))
        try Data(count: 5_000).write(to: root.appendingPathComponent("sibling/s.bin"))
        try Data(count: 3_000).write(to: root.appendingPathComponent("top.bin"))

        let (host, journal) = await MainActor.run {
            let scan = ScanController()
            let journal = Journal()
            scan.journal = { entry in MainActor.assumeIsolated { journal.entries.append(entry) } }
            let cleanup = CleanupController(catalog: [], allowedRoot: root.path,
                                            discovery: { _ in [] }, journal: { _ in })
            return (AppTUIHost(scan: scan, cleanup: cleanup), journal)
        }
        host.start(.path(root.path))
        await until("the scan is over") { host.status.phase == .ready }
        return Session(root: root, host: host, journal: journal)
    }

    private func close(_ session: Session) {
        session.host.goHome()
        try? FileManager.default.removeItem(at: session.root)
    }

    /// Lets the controllers' work land, as the frame loop's wait for a key does.
    private func until(_ what: String, timeout: TimeInterval = 60, sourceLocation: SourceLocation = #_sourceLocation,
                       _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("timed out waiting until \(what)", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func nextNote(_ host: AppTUIHost, sourceLocation: SourceLocation = #_sourceLocation) async -> String {
        var note: String?
        await until("something is said", sourceLocation: sourceLocation) {
            note = note ?? host.takeNote()
            return note != nil
        }
        return note ?? ""
    }

    private func folder(_ name: String, in session: Session) throws -> TUITarget {
        let node = try #require(session.host.root?.children.first { $0.name == name })
        return .folder(node, path: session.path + "/" + name)
    }

    // MARK: Deleting

    @Test func aFolderIsDeletedAndSaidSo() async throws {
        let session = try await open()
        defer { close(session) }
        let before = session.host.status.onDisk
        let target = try #require(session.host.deletion(of: folder("A", in: session)))
        #expect(target.path == session.path + "/A")
        #expect(target.isDirectory)

        session.host.delete(target, permanently: true)
        #expect(await nextNote(session.host) == "Deleted — A (\(Format.bytes(target.bytes)))")
        #expect(session.host.status.busy == nil)

        #expect(!session.exists("A"))
        #expect(session.exists("sibling/s.bin"))
        #expect(session.host.root?.children.map(\.name) == ["sibling"])
        #expect(session.host.status.onDisk < before)

        let entries = await session.journal.entries
        #expect(entries.map(\.phase) == [.started, .finished])
        #expect(entries.allSatisfy { $0.targetID == "terminal-delete" && $0.paths == [target.path] })
        #expect(entries.last?.removed == 1)
    }

    @Test func aFileIsDeletedAndItsFolderStays() async throws {
        let session = try await open()
        defer { close(session) }
        var files: [TUIFile] = []
        await until("the files are listed") {
            files = session.host.files(in: session.path + "/A")
            return !files.isEmpty
        }
        let file = try #require(files.first { $0.name == "a.bin" })
        let target = try #require(session.host.deletion(of: .file(file, in: session.path + "/A")))
        #expect(target.path == session.path + "/A/a.bin")
        #expect(!target.isDirectory)

        session.host.delete(target, permanently: true)
        #expect(await nextNote(session.host) == "Deleted — a.bin (\(Format.bytes(file.bytes)))")
        #expect(!session.exists("A/a.bin"))
        #expect(session.exists("A/inner/deep.bin"))
        #expect(await session.journal.entries.last?.paths == [target.path])
    }

    /// What the question named went away while it was open: nothing else is
    /// deleted in its place, by either way of deleting.
    @Test(arguments: [true, false])
    func whatIsGoneByTheTimeOfTheAnswerIsRefused(permanently: Bool) async throws {
        let session = try await open()
        defer { close(session) }
        let target = try #require(session.host.deletion(of: folder("A", in: session)))
        try FileManager.default.removeItem(at: session.root.appendingPathComponent("A"))

        session.host.delete(target, permanently: permanently)
        #expect(await nextNote(session.host).hasPrefix("“A” is no longer"))
        #expect(session.exists("sibling/s.bin"))
        #expect(await session.journal.entries.isEmpty)
    }

    @Test func aLinkThatTookTheFoldersPlaceIsNotFollowed() async throws {
        let session = try await open()
        defer { close(session) }
        let target = try #require(session.host.deletion(of: folder("A", in: session)))
        try FileManager.default.removeItem(at: session.root.appendingPathComponent("A"))
        try FileManager.default.createSymbolicLink(at: session.root.appendingPathComponent("A"),
                                                   withDestinationURL: session.root.appendingPathComponent("sibling"))

        session.host.delete(target, permanently: true)
        #expect(await nextNote(session.host).hasPrefix("“A” is no longer"))
        #expect(session.exists("sibling/s.bin"))
        #expect(session.exists("A"))
    }

    @Test func theRootAndUnknownPathsAreNoTarget() async throws {
        let session = try await open()
        defer { close(session) }
        let root = try #require(session.host.root)
        #expect(session.host.deletion(of: .folder(root, path: session.path)) == nil)
        #expect(session.host.deletion(of: .folder(root, path: session.path + "/nowhere")) == nil)
        #expect(session.host.files(in: session.path + "/nowhere").isEmpty)
    }

    /// The row on screen may show a folder that was read again since.
    @Test func aFolderReadAgainIsStillTheSameTarget() async throws {
        let session = try await open()
        defer { close(session) }
        let shown = try folder("A", in: session)
        try Data(count: 200_000).write(to: session.root.appendingPathComponent("A/late.bin"))
        session.host.rescan(session.path + "/A")
        #expect(await nextNote(session.host) == "Re-read A from disk")

        let target = try #require(session.host.deletion(of: shown))
        #expect(target.bytes > 100_000)
        session.host.delete(target, permanently: true)
        #expect(await nextNote(session.host).hasPrefix("Deleted — A"))
        #expect(!session.exists("A"))

        session.host.rescan(session.path + "/A")
        #expect(await nextNote(session.host) == "A is no longer in the scan")
    }

    @Test func oneThingAtATime() async throws {
        let session = try await open()
        defer { close(session) }
        let first = try #require(session.host.deletion(of: folder("A", in: session)))
        let second = try #require(session.host.deletion(of: folder("sibling", in: session)))
        // The work itself happens on the main actor: held here, the first one
        // cannot be over by the time of the second.
        let refusal = await MainActor.run {
            session.host.delete(first, permanently: true)
            session.host.delete(second, permanently: true)
            return session.host.takeNote()
        }
        #expect(refusal == "Something is already running — try again once it is done")
        #expect(await nextNote(session.host).hasPrefix("Deleted — A"))
        #expect(session.exists("sibling"))
    }

    /// From the key to the disk, through the interface.
    @Test func theAnswerDeletesWhatTheQuestionNamed() async throws {
        let session = try await open()
        defer { close(session) }
        let app = TUIApp(host: session.host, loadSources: false)
        app.start(.path(session.path))
        func frame() -> String {
            app.refresh()
            return app.render(width: 120, height: 24).joined(separator: "\n")
        }
        // As the interface last saw it: that is what decides whether `D` asks.
        await until("the scan is over") { frame().contains("sibling/") && app.status.phase == .ready }
        _ = app.apply(.home)
        _ = app.apply(.char("D"))
        guard case .confirm(let question)? = app.overlay else { Issue.record("no question"); return }
        #expect(question.facts.contains(.path(session.path + "/A")))
        _ = frame()
        _ = app.apply(.char("y"))
        await until("the note is shown") { frame().contains("Deleted — A") }
        #expect(!session.exists("A"))
        #expect(session.exists("sibling/s.bin"))
        #expect(!frame().contains("A/ "))
    }

    // MARK: Cleaning

    @Test func cleaningReportsWhatItDidAndWhatItCouldNot() async throws {
        let (root, cache) = try await CleanupTests.makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, journal) = await MainActor.run {
            let journal = Journal()
            let cleanup = CleanupController(
                catalog: [CleanupTests.cleanable([cache.path])], allowedRoot: root.path, discovery: { _ in [] },
                journal: { entry in MainActor.assumeIsolated { journal.entries.append(entry) } })
            return (AppTUIHost(scan: ScanController(), cleanup: cleanup), journal)
        }
        host.loadCleanup()
        await until("the sizes are known") { host.cleanup.phase == .ready }
        #expect(host.cleanup.rows.map(\.paths) == [[cache.path]])
        host.toggleCleanup("test-cache")
        #expect(host.cleanup.selected.count == 1)

        host.cleanSelected()
        let note = await nextNote(host)
        #expect(note.hasPrefix("Freed "))
        #expect(!note.contains("could not"))
        #expect(FileManager.default.fileExists(atPath: cache.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty)
        #expect(await journal.entries.last?.phase == .finished)
    }
}

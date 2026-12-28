import Testing
import Foundation
import Synchronization
@testable import SpaceMatters

/// What a command printed is what the caller gets — or the caller is told that
/// it did not get it. An empty answer that looks like a success is how a busy
/// Mac turned into "no images" and "no volumes".
@Suite struct ProcessOutputTests {

    /// Fill the shared thread pool for as long as `body` runs, the way a few
    /// disk walks do. Let go after a while whatever happens: were the system's
    /// own process machinery to need that pool, this would be slow, not stuck.
    private static func withBusyPool<T>(_ body: () async -> T) async -> T {
        let released = Atomic<Bool>(false)
        let gate = DispatchSemaphore(value: 0)
        let count = 256
        for _ in 0..<count { DispatchQueue.global(qos: .userInitiated).async { gate.wait() } }
        let letGo: @Sendable () -> Void = {
            guard !released.exchange(true, ordering: .relaxed) else { return }
            for _ in 0..<count { gate.signal() }
        }
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 15); letGo() }
        let result = await body()
        letGo()
        return result
    }

    @Test func aBusyThreadPoolLosesNoOutput() async {
        let (waited, blocking) = await Self.withBusyPool {
            async let waited = ProcessRunner.run("/bin/echo", ["hello"], timeout: 60)
            let blocking = ProcessRunner.runSync("/bin/echo", ["hello"], timeout: 60)
            return (await waited, blocking)
        }
        #expect(waited.stdoutString == "hello\n")
        #expect(waited.ok)
        #expect(blocking.stdoutString == "hello\n")
        #expect(blocking.ok)
    }

    /// Something left running still holds the answer's pipe: what came through
    /// is there, and nobody may take it for the whole of it.
    @Test func anAnswerCutShortIsNotAnAnswer() async {
        let r = await ProcessRunner.run("/bin/sh", ["-c", "echo done; sleep 30 & exit 0"], timeout: 20)
        #expect(r.stdoutString.contains("done"))
        #expect(!r.timedOut)
        #expect(!r.ok)
        #expect(r.diagnostic == "its output was cut short")
    }

    /// Only stderr is still held — what `ssh` does when it keeps its connection
    /// for the next command. The answer itself is complete.
    @Test func aToolThatLingersOnStderrHasStillAnswered() async {
        let r = await ProcessRunner.run("/bin/sh", ["-c", "echo done; sleep 30 >/dev/null & exit 0"], timeout: 20)
        #expect(r.stdoutString == "done\n")
        #expect(r.ok)
    }

    /// Cancelling ends the command, tree and all, long before its deadline — and
    /// one cancelled before it started never runs.
    @Test func cancellingEndsTheCommand() async {
        let mark = FileManager.default.temporaryDirectory.appendingPathComponent("sm-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mark) }
        let running = Task {
            await ProcessRunner.run("/bin/sh", ["-c", ": > '\(mark.path)'; exec sleep 60"], timeout: 60)
        }
        #expect(await waitOnMain(timeout: 20) { FileManager.default.fileExists(atPath: mark.path) })
        running.cancel()
        #expect(await !running.value.ok)
        #expect(await !running.value.timedOut)

        let never = mark.path + "-never"
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ProcessRunner.run("/usr/bin/touch", [never])
        }
        #expect(await !early.value.ok)
        #expect(!FileManager.default.fileExists(atPath: never))
    }

    /// Stopping a vendor's cleaner is a request first: it gets to hear it, finish
    /// the file it is on and leave, before anything is forced.
    @Test func aStoppedCommandGetsToWindUp() async {
        let mark = FileManager.default.temporaryDirectory.appendingPathComponent("sm-term-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mark) }
        let script = "trap 'echo wound up; exit 3' TERM; : > '\(mark.path)'; while :; do sleep 0.1; done"
        let running = Task { await ProcessRunner.run("/bin/sh", ["-c", script], timeout: 60) }
        #expect(await waitOnMain(timeout: 20) { FileManager.default.fileExists(atPath: mark.path) })
        running.cancel()
        let r = await running.value
        #expect(r.stdoutString == "wound up\n")
        #expect(r.exitCode == 3)
    }

    // MARK: Environment

    /// What the Finder hands an app is only the system's folders. The usual tool
    /// folders come after it, and the tool's own folder with them.
    @Test func toolsReachTheirHelpersFromTheFinder() {
        let path = ProcessRunner.environment(
            for: "/Users/x/.nvm/versions/node/v24/bin/claude",
            inherited: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"], home: "/Users/x")
        #expect(path["LANG"] == "C")
        let folders = (path["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(Array(folders.prefix(4)) == ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        #expect(folders.contains("/Users/x/.nvm/versions/node/v24/bin"))
        #expect(folders.contains("/opt/homebrew/bin") && folders.contains("/usr/local/bin"))
        #expect(Set(folders).count == folders.count)
    }

    @Test func aPathTheCallerSetsIsLeftAlone() async {
        let set = ProcessRunner.environment(for: "/usr/bin/env", adding: ["PATH": "/only/this", "A": "1"],
                                            inherited: ["PATH": "/usr/bin", "A": "0"], home: "/Users/x")
        #expect(set["PATH"] == "/only/this")
        #expect(set["A"] == "1")
        #expect(ProcessRunner.environment(for: "/bin/ls", inherited: [:], home: "/Users/x")["PATH"]?
            .hasPrefix("/bin:/opt/homebrew/bin") == true)
        let seen = await ProcessRunner.run("/usr/bin/env", [])
        #expect(seen.stdoutString.contains("/opt/homebrew/bin"))
    }

    /// The streamed scan of a machine launches its tool on its own, and `colima`
    /// needs `limactl` there too.
    @Test func aMachineScanReachesTheSameTools() async {
        let root = FSNode(name: "/", parent: nil)
        let scanner = CommandScanner(
            root: root, rootPath: "/r", executable: "/bin/sh",
            arguments: ["-c", #"case "$PATH" in */opt/homebrew/bin*) printf 'f\t8\t10\t/r/a\0' ;; esac"#],
            source: .vm("test"))
        scanner.start()
        #expect(await waitOnMain(timeout: 20) { scanner.isFinished })
        #expect(root.sizeOnDisk == 4096)
    }
}

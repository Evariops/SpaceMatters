import Foundation
import Synchronization

/// Outcome of an external command run through `ProcessRunner`.
struct ProcessResult {
    let stdout: Data
    let stderr: Data
    let exitCode: Int32
    /// True when the watchdog had to kill the process for exceeding its deadline.
    let timedOut: Bool
    /// True when the process ended but its output was still held open by
    /// something it left running: `stdout` is what had arrived by then.
    var incomplete = false

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    /// A clean, non-timed-out, zero-exit run whose whole output is here.
    var ok: Bool { exitCode == 0 && !timedOut && !incomplete }
    /// Short one-line diagnostic for the error channel (stderr, else a code).
    var diagnostic: String {
        if timedOut { return "timed out" }
        if incomplete, exitCode == 0 { return "its output was cut short" }
        let err = stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty { return String(err.prefix(400)) }
        return "exit code \(exitCode)"
    }
}

/// Why a tool gave no answer: which one, how it ended, and the first thing it
/// said about it. Thrown instead of returning something empty — "no volumes" and
/// "the cluster did not answer" must never look alike.
struct ToolFailure: Error, Equatable {
    let message: String
    /// It was still silent at its deadline. Whoever would ask it something else
    /// next would wait just as long.
    var timedOut = false
}

extension ProcessResult {
    /// What the tool printed, or why there is nothing to go by.
    func answer(from executable: String, within timeout: TimeInterval) throws -> String {
        if ok { return stdoutString }
        let tool = (executable as NSString).lastPathComponent
        if timedOut {
            throw ToolFailure(message: "\(tool) did not answer within \(Format.plural(Int64(timeout), "second"))", timedOut: true)
        }
        let complaint = Self.firstComplaint(in: stderrString)
        if exitCode == 0 { throw ToolFailure(message: "\(tool)’s answer was cut short") }
        let ending = exitCode < 0 ? "\(tool) could not be started" : "\(tool) failed (exit \(exitCode))"
        throw ToolFailure(message: complaint.map { "\(ending): \($0)" } ?? ending)
    }

    /// The first line that says something to a person. `kubectl` logs its retries
    /// ahead of it (`E1228 14:03:11.1 4242 memcache.go:265] …`): those come last.
    static func firstComplaint(in stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        func isLog(_ line: String) -> Bool {
            guard let level = line.first, "EWIF".contains(level) else { return false }
            let stamp = line.dropFirst().prefix(5)
            return stamp.count == 5 && stamp.prefix(4).allSatisfy(\.isNumber) && stamp.last == " "
        }
        return (lines.first { !isLog($0) } ?? lines.first).map { String($0.prefix(300)) }
    }
}

/// A thread of its own for work that blocks: a disk walk, a removal, a question
/// to a share whose server is gone. Swift's concurrency pool has one thread per
/// core and never adds any, so a handful of blocked ones there stops everything
/// else that is awaited — the live refresh, a folder being listed, the Trash.
enum OwnThread {
    static func start(_ name: String, _ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.name = "spacematters." + name
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    static func run<T: Sendable>(_ name: String, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { waiter in
            start(name) { waiter.resume(returning: work()) }
        }
    }

    /// Nil when it has not answered within `seconds`. The thread is left to its
    /// wait — nothing ends a call the kernel is waiting on.
    static func run<T: Sendable>(_ name: String, within seconds: TimeInterval,
                                 _ work: @escaping @Sendable () -> T) async -> T? {
        let waiting = Mutex<CheckedContinuation<T?, Never>?>(nil)
        return await withCheckedContinuation { waiter in
            waiting.withLock { $0 = waiter }
            // Whichever comes first; the other finds nobody waiting.
            @Sendable func answer(_ value: T?) {
                waiting.withLock { waiter in
                    defer { waiter = nil }
                    return waiter
                }?.resume(returning: value)
            }
            start(name) { answer(work()) }
            ProcessRunner.deadlines.asyncAfter(deadline: .now() + seconds) { answer(nil) }
        }
    }
}

/// "Never mind", between whoever asked for some work and the thread doing it,
/// which looks at the flag between two steps.
final class StopFlag: Sendable {
    private struct State {
        var raised = false
        var handlers: [@Sendable () -> Void] = []
    }
    private let state = Mutex(State())

    var isRaised: Bool { state.withLock { $0.raised } }

    func raise() {
        let handlers = state.withLock { state in
            state.raised = true
            defer { state.handlers = [] }
            return state.handlers
        }
        handlers.forEach { $0() }
    }

    /// For work that has its own way of being called off. Runs at once when the
    /// flag is already up.
    func whenRaised(_ handler: @escaping @Sendable () -> Void) {
        let late = state.withLock { state in
            if !state.raised { state.handlers.append(handler) }
            return state.raised
        }
        if late { handler() }
    }
}

/// Best-effort signalling of a process **and its whole descendant tree**.
/// `Process.terminate` signals only the direct child: a wrapper (`podman`,
/// `colima`) that fork/execs `ssh` would leave the grandchild alive, still
/// holding the pipes' write ends open — so readers never see EOF and the
/// caller blocks forever. Descendants are enumerated via `proc_listpids`
/// (`PROC_PPID_ONLY`) before anyone is signalled.
enum ProcessTree {
    private static let PROC_PPID_ONLY: UInt32 = 6

    static func children(of pid: pid_t) -> [pid_t] {
        let bytes = proc_listpids(PROC_PPID_ONLY, UInt32(pid), nil, 0)
        guard bytes > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 16)
        let filled = proc_listpids(PROC_PPID_ONLY, UInt32(pid), &buf,
                                   Int32(buf.count * MemoryLayout<pid_t>.stride))
        guard filled > 0 else { return [] }
        return buf.prefix(Int(filled) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// Signal `pid` and every live descendant. The tree is collected before the
    /// first kill (a dead parent re-parents its children away from us).
    static func signal(_ pid: pid_t, _ sig: Int32) {
        var all: [pid_t] = []
        var frontier = [pid]
        while let next = frontier.popLast() {
            let kids = children(of: next)
            all.append(contentsOf: kids)
            frontier.append(contentsOf: kids)
        }
        for p in all { kill(p, sig) }
        kill(pid, sig)
    }
}

/// Runs external commands (`podman`, `kubectl`, `colima`…) with a **hard
/// timeout** and cooperative cancellation. Every one-shot shell-out goes through
/// here so an unreachable API server or a wedged VM can never freeze the UI: the
/// whole process tree is terminated (SIGTERM, then SIGKILL) instead of blocking
/// forever.
///
/// Both pipes are drained on background threads to avoid the classic full-pipe
/// deadlock (a chatty child that fills the pipe while we wait on exit). Threads
/// of their own, never the shared pool: a few disk walks are enough to keep all
/// of its threads busy, and a reader still waiting for one when the command ends
/// leaves an empty answer that looks like a real one.
enum ProcessRunner {
    /// Deadlines are kept on a queue of our own for the same reason: a watchdog
    /// that waits its turn behind what it is guarding against guards nothing.
    fileprivate static let deadlines = DispatchQueue(label: "spacematters.process-deadlines", qos: .userInitiated)

    // MARK: Environment

    /// Where the tools this app runs, and the helpers those run in turn, are
    /// usually installed.
    static func toolFolders(home: String = NSHomeDirectory()) -> [String] {
        ["/opt/homebrew/bin", "/usr/local/bin", "/opt/podman/bin", "/opt/local/bin", "/usr/bin", "/bin",
         home + "/.local/bin", home + "/.krew/bin", home + "/google-cloud-sdk/bin"]
    }

    /// `environment` over the inherited one, with a PATH that reaches the usual
    /// tool folders. An app opened from the Finder inherits only the system's:
    /// `colima` then cannot find `limactl`, `kubectl` its login plugin, nor any
    /// Node script `node`. What the environment already lists comes first, and a
    /// PATH the caller sets is left as it is.
    static func environment(
        for executable: String, adding environment: [String: String]? = nil,
        inherited: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()
    ) -> [String: String] {
        var seen: Set<String> = []
        var folders: [String] = (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
        // A tool installed out of the way usually has its own helpers beside it.
        folders.append((executable as NSString).deletingLastPathComponent)
        folders += toolFolders(home: home)
        folders += ["/usr/sbin", "/sbin"]
        let path = folders.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        return inherited.merging(["PATH": path]) { _, ours in ours }
            .merging(environment ?? [:]) { _, callers in callers }
    }

    // MARK: Running

    /// Synchronous run with a deadline, for the command-line modes. Anything with
    /// a task to wait in uses `run`, which can be cancelled and holds no thread of
    /// the concurrency pool. `environment` is merged over the inherited one.
    static func runSync(_ executable: String, _ args: [String], timeout: TimeInterval = 20,
                        environment: [String: String]? = nil) -> ProcessResult {
        execute(command(executable, args, environment), timeout: timeout, stop: StopRequest())
    }

    /// Async run with the same deadline, plus cooperative cancellation: cancelling
    /// the surrounding `Task` ends the process — or keeps it from starting —
    /// instead of waiting it out.
    static func run(_ executable: String, _ args: [String], timeout: TimeInterval = 20,
                    environment: [String: String]? = nil) async -> ProcessResult {
        let command = command(executable, args, environment)
        let stop = StopRequest()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<ProcessResult, Never>) in
                OwnThread.start("process") {
                    cont.resume(returning: execute(command, timeout: timeout, stop: stop))
                }
            }
        } onCancel: {
            if let process = stop.request() { end(process) }
        }
    }

    // MARK: Core

    private struct Command: @unchecked Sendable {
        let process: Process
        let out: Pipe
        let err: Pipe
    }

    private static func command(_ executable: String, _ args: [String], _ environment: [String: String]?) -> Command {
        let command = Command(process: Process(), out: Pipe(), err: Pipe())
        command.process.executableURL = URL(fileURLWithPath: executable)
        command.process.arguments = args
        command.process.environment = Self.environment(for: executable, adding: environment)
        // Nothing here answers a prompt, and in `--tui` the inherited stdin is the
        // keyboard: an `ssh` left holding it eats keystrokes meant for the app.
        command.process.standardInput = FileHandle.nullDevice
        command.process.standardOutput = command.out
        command.process.standardError = command.err
        return command
    }

    /// Whether the caller still wants the command, shared between the thread that
    /// launches it and whoever cancels. Exactly one of the two sees the other: a
    /// cancellation either finds a process to end, or keeps it from starting.
    private final class StopRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var requested = false
        private var process: Process?

        /// The process to end, when one was launched.
        func request() -> Process? {
            lock.lock(); defer { lock.unlock() }
            requested = true
            return process
        }

        /// Launch unless told otherwise. False when nobody wants it any more.
        func launch(_ process: Process) throws -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !requested else { return false }
            // A child starts with the signal mask of the thread that launched it,
            // and one descended from a pool thread holds SIGTERM back: the tool
            // would sit out its warning and be killed without a word.
            var none = sigset_t(), ours = sigset_t()
            sigemptyset(&none)
            pthread_sigmask(SIG_SETMASK, &none, &ours)
            defer { pthread_sigmask(SIG_SETMASK, &ours, nil) }
            try process.run()
            self.process = process
            return true
        }
    }

    /// SIGTERM the whole tree (grandchildren like a wrapper's `ssh` included),
    /// SIGKILL shortly after if still alive.
    private static func end(_ process: Process) {
        guard process.isRunning else { return }
        ProcessTree.signal(process.processIdentifier, SIGTERM)
        deadlines.asyncAfter(deadline: .now() + 2) {
            if process.isRunning { ProcessTree.signal(process.processIdentifier, SIGKILL) }
        }
    }

    private static func execute(_ command: Command, timeout: TimeInterval, stop: StopRequest) -> ProcessResult {
        let process = command.process
        do {
            guard try stop.launch(process) else {
                return ProcessResult(stdout: Data(), stderr: Data("cancelled".utf8), exitCode: -1, timedOut: false)
            }
        } catch {
            return ProcessResult(stdout: Data(), stderr: Data("\(error)".utf8), exitCode: -1, timedOut: false)
        }

        // Drain both pipes concurrently so the child never blocks on a full pipe.
        // Buffers live behind a lock: if an untracked descendant survives the
        // kill with our pipe open, we return the partial data instead of
        // blocking forever, and the straggler reader finishes in its own time.
        let buffers = PipeBuffers()
        let out = DispatchGroup(), err = DispatchGroup()
        out.enter()
        OwnThread.start("process") { drain(command.out.fileHandleForReading) { buffers.appendOut($0) }; out.leave() }
        err.enter()
        OwnThread.start("process") { drain(command.err.fileHandleForReading) { buffers.appendErr($0) }; err.leave() }

        let timedOut = Atomic<Bool>(false)
        let watchdog = DispatchWorkItem {
            guard process.isRunning else { return }
            timedOut.store(true, ordering: .relaxed)
            end(process)
        }
        deadlines.asyncAfter(deadline: .now() + timeout, execute: watchdog)

        process.waitUntilExit()
        watchdog.cancel()
        // Both pipes EOF as soon as the tree is dead; the bounded wait only cuts
        // off a daemon that outlived the command with our pipe open. Its answer is
        // on stdout: one held open there is an answer we may not have. On stderr it
        // costs a complaint at worst — `ssh` leaves its shared connection there.
        let deadline = DispatchTime.now() + 3
        let cutShort = out.wait(timeout: deadline) == .timedOut
        _ = err.wait(timeout: deadline)

        let (outData, errData) = buffers.snapshot()
        return ProcessResult(
            stdout: outData,
            stderr: errData,
            exitCode: process.terminationStatus,
            timedOut: timedOut.load(ordering: .relaxed),
            incomplete: cutShort
        )
    }

    /// Incremental read so a timeout snapshot still holds everything received so
    /// far — `readDataToEndOfFile` would only publish at EOF, i.e. never when a
    /// straggler keeps the pipe open, losing the whole output.
    private static func drain(_ handle: FileHandle, _ sink: (Data) -> Void) {
        while true {
            let chunk = handle.availableData // blocks until data; empty == EOF
            if chunk.isEmpty { return }
            sink(chunk)
        }
    }

    /// stdout/stderr accumulators shared with the drain threads.
    private final class PipeBuffers: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        func appendOut(_ d: Data) { lock.lock(); out.append(d); lock.unlock() }
        func appendErr(_ d: Data) { lock.lock(); err.append(d); lock.unlock() }
        func snapshot() -> (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
    }
}

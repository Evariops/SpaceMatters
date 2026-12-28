import Foundation
import Synchronization

/// Scans a filesystem that isn't reachable by host syscalls (inside a Podman or
/// Colima VM) by running a streamed `find` over SSH and parsing its output **as
/// it arrives**. Output format (one record per line):
///
///     <type>\t<blocks>\t<bytes>\t<path>
///
/// where blocks are 512-byte units (→ on-disk size) and bytes is the logical
/// size. We read the pipe incrementally (never block until completion), so the
/// tree and sizes fill in live exactly like the local scanner.
final class CommandScanner: ScanBackend {
    let root: FSNode
    private let rootPath: String
    private let executable: String
    private let arguments: [String]
    let source: ScanSource

    private let dirCountAtomic = Atomic<Int64>(0)
    private let errAtomic = Atomic<Int64>(0)

    private var process: Process?
    private var thread: Thread?
    private let finishLock = NSLock()
    private var finished = false
    private let cancelledFlag = Atomic<Bool>(false)

    private let failureLock = NSLock()
    private var _failure: String?
    var failure: String? { failureLock.lock(); defer { failureLock.unlock() }; return _failure }
    private func setFailure(_ msg: String) { failureLock.lock(); if _failure == nil { _failure = msg }; failureLock.unlock() }

    // Touched only by the single reader thread. Keyed by the path's raw bytes,
    // which is what tells two folders apart over there: as `String`s, the two
    // spellings of an accented name compare equal, and every byte sequence that
    // isn't UTF-8 decodes to the same replacement character.
    private var nodes: [[UInt8]: FSNode] = [:]
    private var largestFile: [ObjectIdentifier: Int64] = [:]

    private let extLock = NSLock()
    private var extStats: [ExtKey: ExtStat] = [:]

    init(root: FSNode, rootPath: String, executable: String, arguments: [String], source: ScanSource) {
        self.root = root
        self.rootPath = rootPath
        self.executable = executable
        self.arguments = arguments
        self.source = source
    }

    func diagnostics() -> String {
        "\(executable) \(arguments.joined(separator: " "))"
    }

    // MARK: ScanBackend

    func start() {
        nodes[Array(rootPath.utf8)] = root

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessRunner.environment(for: executable)
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        // `ssh` reads its standard input, and ours is the keyboard when the app
        // runs in a terminal: left inherited, it eats keystrokes.
        process.standardInput = FileHandle.nullDevice

        let thread = Thread { [weak self] in
            self?.readLoop(outPipe.fileHandleForReading, errHandle: errPipe.fileHandleForReading, process: process)
        }
        thread.stackSize = 4 << 20
        thread.name = "spacematters.vm-scanner"
        self.thread = thread

        do {
            try process.run()
        } catch {
            errAtomic.wrappingAdd(1, ordering: .relaxed)
            setFailure("Could not launch the scan command: \(error.localizedDescription)")
            markFinished()
            return
        }
        // Published only once launched: `terminate()` on a never-launched
        // Process raises NSInvalidArgumentException, and `cancel()` can arrive
        // at any time (Home after a failed start).
        self.process = process
        if cancelledFlag.load(ordering: .relaxed) { cancel(); return }
        thread.start()
    }

    func cancel() {
        cancelledFlag.store(true, ordering: .relaxed)
        // Kill the whole tree: the executable is often a wrapper (podman,
        // colima) whose `ssh` child would otherwise survive, hold the pipes'
        // write ends open, and leave the reader threads blocked for good.
        if let p = process, p.isRunning {
            ProcessTree.signal(p.processIdentifier, SIGTERM)
        }
        markFinished()
    }

    var isFinished: Bool {
        finishLock.lock(); defer { finishLock.unlock() }
        return finished
    }

    var directoryCount: Int64 { dirCountAtomic.load(ordering: .relaxed) }
    var scanErrorCount: Int64 { errAtomic.load(ordering: .relaxed) }

    func snapshotExtensions(limit: Int) -> [ExtRow] {
        extLock.lock()
        let copy = extStats
        extLock.unlock()

        var rows = copy.map { key, stat in
            ExtRow(key: key, name: key.displayName, logical: stat.logical, physical: stat.physical, count: stat.count)
        }
        rows.sort { $0.physical > $1.physical }
        if rows.count > limit { rows.removeLast(rows.count - limit) }
        return rows
    }

    // MARK: Streaming reader

    private func readLoop(_ handle: FileHandle, errHandle: FileHandle, process: Process) {
        // Drain stderr concurrently: `find` can emit many "Permission denied"
        // lines, which would otherwise fill the stderr pipe and deadlock stdout.
        let errBox = Mutex<Data>(Data())
        let errThread = Thread { errBox.withLock { $0 = errHandle.readDataToEndOfFile() } }
        errThread.stackSize = 1 << 20
        errThread.start()

        var pending = Data()
        while true {
            let chunk = handle.availableData // returns as soon as bytes arrive; empty == EOF
            if chunk.isEmpty { break }
            if cancelledFlag.load(ordering: .relaxed) { break } // stop feeding the tree after Stop
            pending.append(chunk)

            // Parse every complete NUL-terminated record; keep the remainder.
            var searchStart = pending.startIndex
            while let nul = pending[searchStart...].firstIndex(of: 0x00) {
                parse(pending[searchStart..<nul])
                searchStart = pending.index(after: nul)
            }
            if searchStart > pending.startIndex {
                pending.removeSubrange(pending.startIndex..<searchStart)
            }
        }
        if !cancelledFlag.load(ordering: .relaxed), !pending.isEmpty { parse(pending[...]) }
        flushAccumulator() // propagate the final directory's batch

        process.waitUntilExit()
        // Let stderr finish (EOF after exit). Not `isExecuting`: that is also false
        // for a thread that hasn't had its first turn yet, and what a quick
        // command complained about would be lost.
        while !errThread.isFinished { usleep(2000) }

        // Diagnose a hard failure: a non-zero exit, or a "successful" run that
        // produced nothing (busybox `find` without -printf, missing stdbuf, sudo
        // denied) — the difference between "empty volume" and "broken scan".
        // An exit of 1 after results is neither: `find` ends that way as soon as
        // one folder was off limits or vanished under it, having listed all the
        // rest. Anything else (255: `ssh` lost the connection) is a scan cut
        // short, whatever it had time to print.
        if !cancelledFlag.load(ordering: .relaxed) {
            let errText = errBox.withLock { String(decoding: $0, as: UTF8.self) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let code = process.terminationStatus
            let produced = root.fileCount.load(ordering: .relaxed) > 0 || dirCountAtomic.load(ordering: .relaxed) > 1
            if code == 1, produced, process.terminationReason == .exit {
                let skipped = errText.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("find:") }.count
                errAtomic.wrappingAdd(Int64(max(1, skipped)), ordering: .relaxed)
            } else if code != 0 {
                setFailure("Scan command failed (exit \(code)).\(errText.isEmpty ? "" : "\n\(String(errText.prefix(400)))")")
            } else if !produced {
                setFailure("Scan produced no results — the VM may lack GNU find / stdbuf, or sudo was denied.\(errText.isEmpty ? "" : "\n\(String(errText.prefix(400)))")")
            }
        }

        nodes.removeAll()
        largestFile.removeAll()
        markFinished()
    }

    private func parse(_ line: Data) {
        let bytes = [UInt8](line)
        guard bytes.count >= 7 else { return }

        var t1 = -1, t2 = -1, t3 = -1
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x09 {
                if t1 < 0 { t1 = i }
                else if t2 < 0 { t2 = i }
                else { t3 = i; break }
            }
            i += 1
        }
        guard t1 >= 1, t2 > t1, t3 > t2, t3 + 1 < bytes.count else { return }

        let type = bytes[0]
        // Reject records whose numbers overflow instead of injecting garbage
        // sizes into the tree (under -Ounchecked the trap would become a
        // silent wraparound). The remote stream is not trusted input.
        guard let blocks = asciiInt(bytes, t1 + 1, t2),
              let logical = asciiInt(bytes, t2 + 1, t3) else {
            errAtomic.wrappingAdd(1, ordering: .relaxed)
            return
        }
        let (physical, overflow) = blocks.multipliedReportingOverflow(by: 512)
        guard !overflow else {
            errAtomic.wrappingAdd(1, ordering: .relaxed)
            return
        }
        let path = Array(bytes[(t3 + 1)...])
        let (parentPath, name) = Self.split(path)

        if type == 0x64 { // 'd' directory
            if nodes[path] != nil { // the root, or a folder listed twice
                dirCountAtomic.wrappingAdd(1, ordering: .relaxed)
                return
            }
            let parent = nodes[parentPath] ?? root
            let node = FSNode(name: String(decoding: name, as: UTF8.self), parent: parent, isDirectory: true)
            parent.appendChild(node)
            nodes[path] = node
            dirCountAtomic.wrappingAdd(1, ordering: .relaxed)
        } else { // file, symlink, etc.
            let parent = nodes[parentPath] ?? root
            // `find` lists a directory's files consecutively: accumulate them and
            // walk the ancestor chain once per directory, not once per file.
            if parent !== accParent { flushAccumulator() }
            accParent = parent
            accLogical += logical; accPhysical += physical; accCount += 1
            // `find` reports no BSD flags, but fewer blocks than bytes means
            // holes — the Docker.raw / VM disk-image case this stream is full of.
            // (ext4 has no transparent compression to mistake it for.)
            if physical < logical { accSparseExcess += logical - physical }

            let key = name.withUnsafeBytes { raw in
                raw.baseAddress.map { ExtKey(name: $0, length: raw.count) } ?? ExtKey.none
            }
            extLock.lock()
            extStats[key, default: ExtStat()].add(logical: logical, physical: physical)
            extLock.unlock()

            // Colour the folder by its largest file's type (cheap, looks right).
            let pid = ObjectIdentifier(parent)
            if physical > (largestFile[pid] ?? -1) {
                largestFile[pid] = physical
                parent.updateDominantExt(key)
            }
        }
    }

    // Batched ancestor propagation (see file branch above).
    private var accParent: FSNode?
    private var accLogical: Int64 = 0
    private var accPhysical: Int64 = 0
    private var accCount: Int64 = 0
    private var accSparseExcess: Int64 = 0

    private func flushAccumulator() {
        guard let parent = accParent, accCount > 0 else { accParent = nil; return }
        parent.adjustDirectFiles(logical: accLogical, physical: accPhysical, count: accCount,
                                 sparseExcess: accSparseExcess)
        var node: FSNode? = parent
        while let cur = node {
            cur.aggLogical.wrappingAdd(accLogical, ordering: .relaxed)
            cur.aggPhysical.wrappingAdd(accPhysical, ordering: .relaxed)
            cur.fileCount.wrappingAdd(accCount, ordering: .relaxed)
            if accSparseExcess != 0 { cur.aggSparseExcess.wrappingAdd(accSparseExcess, ordering: .relaxed) }
            node = cur.parent
        }
        accParent = nil; accLogical = 0; accPhysical = 0; accCount = 0; accSparseExcess = 0
    }

    /// `nil` on Int64 overflow (≥ 20 digits) — the caller drops the record.
    private func asciiInt(_ b: [UInt8], _ lo: Int, _ hi: Int) -> Int64? {
        var value: Int64 = 0
        var i = lo
        while i < hi {
            let c = b[i]
            if c >= 0x30 && c <= 0x39 {
                let (m, mo) = value.multipliedReportingOverflow(by: 10)
                if mo { return nil }
                let (a, ao) = m.addingReportingOverflow(Int64(c - 0x30))
                if ao { return nil }
                value = a
            }
            i += 1
        }
        return value
    }

    /// On bytes, like the keys: `/` followed by a combining accent is a single
    /// `Character`, so a `String` would not find that slash at all.
    private static func split(_ path: [UInt8]) -> (parent: [UInt8], name: ArraySlice<UInt8>) {
        let slash: UInt8 = 0x2F
        guard let idx = path.lastIndex(of: slash) else { return ([slash], path[...]) }
        return (idx == 0 ? [slash] : Array(path[..<idx]), path[(idx + 1)...])
    }

    private func markFinished() {
        finishLock.lock(); finished = true; finishLock.unlock()
    }
}

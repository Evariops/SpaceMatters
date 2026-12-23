import Foundation

/// The running app's side of connected mode — SPEC-14 §3.5.
///
/// A Unix domain socket in the app's support directory. One accept loop on a
/// dedicated thread, one session at a time (an MCP session *is* one client), and
/// the very same `MCPServer` request handling the standalone process runs — only
/// the transport differs.
///
/// The socket is the discovery mechanism too: `--mcp` tries to connect, and its
/// absence is what "the app isn't running" means. Nothing listens on a network
/// interface, so this never leaves the machine.
final class MCPSocketServer: @unchecked Sendable {

    static var socketPath: String {
        NSHomeDirectory() + "/Library/Application Support/SpaceMatters/mcp.sock"
    }

    private let server: MCPServer
    private let path: String
    private var listenFD: Int32 = -1
    private var thread: Thread?
    private var stopping = false

    /// `path` is a parameter for tests only: the default is the rendezvous every
    /// client knows, and a test that bound it would take it from a running app.
    init(source: any MCPScanSource, path: String = MCPSocketServer.socketPath) {
        self.server = MCPServer(source: source)
        self.path = path
    }

    func start() {
        guard listenFD < 0 else { return }
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // A socket file left behind by a crash would make bind() fail forever.
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd); return
        }
        withUnsafeMutablePointer(to: &address.sun_path) { raw in
            raw.withMemoryRebound(to: CChar.self, capacity: pathBytes.count + 1) { dst in
                for (i, byte) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: byte) }
                dst[pathBytes.count] = 0
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0 else {
            NSLog("[SpaceMatters] MCP socket bind failed: %d", errno); close(fd); return
        }
        // Owner-only: this hands out a full map of the user's disk. Before
        // `listen`, so there is no moment when someone else could connect.
        chmod(path, 0o600)
        // Here, not on each connection: they inherit it, and on one whose client
        // has already left macOS refuses the option — just when it is needed.
        Self.surviveHangUps(fd)
        guard listen(fd, 16) == 0 else {
            NSLog("[SpaceMatters] MCP socket listen failed: %d", errno); close(fd); return
        }
        NSLog("[SpaceMatters] MCP socket listening at %@", path)

        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "spacematters.mcp.socket"
        thread.stackSize = 512 * 1024
        thread.start()
        self.thread = thread
    }

    func stop() {
        stopping = true
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        unlink(path)
    }

    /// A peer that leaves while we write to it must cost us its session, not the
    /// process: writing to a closed socket raises SIGPIPE, whose default action
    /// is to terminate — here, the whole app. With this the write returns EPIPE.
    static func surviveHangUps(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private func acceptLoop(_ fd: Int32) {
        while !stopping {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if stopping || errno == EBADF || errno == EINVAL { return }
                // A recoverable error (EINTR, EMFILE) must not become a spin at
                // 100% CPU on a listener that will never accept again.
                if errno != EINTR { usleep(50_000) }
                continue
            }
            // One thread per connection. Serving inline blocked the accept loop
            // for a whole session's lifetime — a second session then queued
            // behind it, and once the backlog filled, further ones were refused
            // and silently fell back to re-scanning from scratch.
            let thread = Thread { [weak self] in
                self?.serve(client)
                close(client)
            }
            thread.name = "spacematters.mcp.session"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }

    /// Is the published socket actually reachable? A path can outlive the
    /// listener that owned it — a second app instance unlinks and re-binds it,
    /// and an instance that dies without `applicationWillTerminate` leaves the
    /// file pointing at a dead inode. Either way clients get ECONNREFUSED while
    /// the file sits there looking healthy, so this is checked rather than
    /// assumed.
    static func isReachable() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return connectSocket(fd, to: socketPath) == 0
    }

    /// Fills a `sockaddr_un` and connects. Shared with the relay so the two can
    /// never disagree about how the address is built.
    static func connectSocket(_ fd: Int32, to path: String) -> Int32 {
        surviveHangUps(fd)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        withUnsafeMutablePointer(to: &address.sun_path) { raw in
            raw.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { dst in
                for (i, byte) in bytes.enumerated() { dst[i] = CChar(bitPattern: byte) }
                dst[bytes.count] = 0
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
    }

    private func serve(_ client: Int32) {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while !stopping {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { return } // client closed, or the read failed: session over
            pending.append(contentsOf: buffer[0..<n])
            // Line-framed, exactly like stdio — one JSON-RPC message per line.
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[..<newline], as: UTF8.self)
                pending.removeSubrange(...newline)
                guard let response = server.respond(toLine: line) else { continue }
                guard let data = try? JSONSerialization.data(
                    withJSONObject: response, options: [.withoutEscapingSlashes]) else { continue }
                var out = data
                out.append(0x0A)
                out.withUnsafeBytes { raw in
                    var sent = 0
                    while sent < raw.count {
                        let wrote = write(client, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                        if wrote <= 0 { return }
                        sent += wrote
                    }
                }
            }
        }
    }
}

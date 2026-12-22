import Foundation

/// Newline-delimited JSON-RPC 2.0 over stdin/stdout — the MCP stdio transport.
///
/// Hand-rolled on `JSONSerialization` rather than pulled in as a dependency:
/// the protocol surface this server needs is three methods and one notification,
/// and the messages are dynamic by nature (a tool's arguments have no static
/// shape), so `Codable` would buy ceremony rather than safety.
enum JSONRPC {

    /// Errors as the spec numbers them, plus the one application code we raise.
    enum Code: Int {
        case parseError = -32700
        case invalidRequest = -32600
        case methodNotFound = -32601
        case invalidParams = -32602
        case internalError = -32603
    }

    struct Request {
        /// Absent for notifications — which must never be answered.
        let id: Any?
        let method: String
        let params: [String: Any]
        var isNotification: Bool { id == nil }
    }

    /// stdout is the protocol channel: **nothing** may print to it but responses.
    /// Diagnostics go to stderr, where the host shows them as server logs.
    static func log(_ message: String) {
        FileHandle.standardError.write(Data("[spacematters-mcp] \(message)\n".utf8))
    }

    private static let outLock = NSLock()

    static func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else {
            log("failed to encode a response — dropping it")
            return
        }
        outLock.lock()
        defer { outLock.unlock() }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    /// Parse one line. `nil` for a blank line or anything unparseable — a
    /// malformed line must not kill the loop, because the session behind it is
    /// still alive and its next message may be fine.
    static func parse(line: String) -> Request? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String else { return nil }
        return Request(id: object["id"],
                       method: method,
                       params: object["params"] as? [String: Any] ?? [:])
    }

    /// The error owed to a line `parse` could make nothing of, or `nil` when
    /// silence is right. Without it, a host whose request was cut or garbled
    /// waits for an answer until its own timeout.
    static func refusal(line: String) -> [String: Any]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let value = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed])
        guard let value else {
            return ["jsonrpc": "2.0", "id": NSNull(),
                    "error": ["code": Code.parseError.rawValue, "message": "not valid JSON"] as [String: Any]]
        }
        let object = value as? [String: Any]
        // A response to something this server never asked: not a request at all.
        if object?["result"] != nil || object?["error"] != nil { return nil }
        return ["jsonrpc": "2.0", "id": object?["id"] ?? NSNull(),
                "error": ["code": Code.invalidRequest.rawValue,
                          "message": "not a JSON-RPC request"] as [String: Any]]
    }

    /// Blocking read loop over stdin. Returns when the stream closes — which is
    /// how an MCP host says "session over".
    static func serve(_ answer: (String) -> [String: Any]?) {
        while let line = readLine(strippingNewline: true) {
            if let response = answer(line) { send(response) }
        }
    }
}

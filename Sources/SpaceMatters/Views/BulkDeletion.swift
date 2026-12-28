import Foundation

/// The rules of a deletion that can cover several rows, kept free of any view so
/// they can be tested: what is really in the selection, and when it is big
/// enough to ask first.
enum BulkDeletion {
    typealias Target = ScanController.DeletionTarget

    /// Moving to the Trash is reversible, so ⌘⌫ acts at once. Beyond this it
    /// asks: a stray ⌘A before it is a whole outline, not a folder.
    static let confirmAboveItems = 10
    static let confirmAboveBytes: Int64 = 1 << 30

    /// `targets` without what already leaves with another one. Trashing a folder
    /// takes its content along; asking for the content again would find nothing
    /// there and report a failure that never happened.
    static func topLevel(_ targets: [Target]) -> [Target] {
        let folders = Set(targets.lazy.filter(\.isDirectory).map(\.path))
        var seen = Set<String>()
        return targets.filter { target in
            seen.insert(target.path).inserted && !ancestors(of: target.path).contains(where: folders.contains)
        }
    }

    static func needsConfirmation(_ targets: [Target]) -> Bool {
        targets.count > confirmAboveItems || totalBytes(targets) > confirmAboveBytes
    }

    static func totalBytes(_ targets: [Target]) -> Int64 {
        targets.reduce(0) { $0 + $1.bytes }
    }

    /// "“build” (4.2 GiB)" for one item, "12 items (4.2 GiB)" for several.
    static func summary(_ targets: [Target]) -> String {
        let size = Format.bytes(totalBytes(targets))
        if targets.count == 1, let only = targets.first { return "“\(only.name)” (\(size))" }
        return "\(Format.count(Int64(targets.count))) items (\(size))"
    }

    /// What to say to someone who asks to delete before the scan is over.
    static let refusalDuringScan =
        "Nothing can be deleted while the scan is running. Wait for it to end, or stop it, then try again."

    /// The message for what stayed in place, in the words of each refusal.
    /// `nil` when everything went.
    static func report(_ problems: [String]) -> String? {
        guard !problems.isEmpty else { return nil }
        let shown = problems.prefix(3).joined(separator: "\n")
        return problems.count > 3 ? shown + "\n… and \(problems.count - 3) more." : shown
    }

    private static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var rest = Substring(path)
        while let slash = rest.lastIndex(of: "/"), slash != rest.startIndex {
            rest = rest[..<slash]
            result.append(String(rest))
        }
        return path == "/" ? result : result + ["/"]
    }
}

extension ScanController.RemovalOutcome {
    /// Why nothing was removed, ready to show; `nil` when it worked.
    var problem: String? {
        switch self {
        case .removed: return nil
        case .refused(let reason), .failed(let reason): return reason
        }
    }
}

/// Moves resolved targets to the Trash, as one operation, and reports what did
/// not go. Shared by the outline and both maps, so none of them can delete
/// in silence.
@MainActor
enum TrashAction {
    static func run(_ targets: [ScanController.DeletionTarget], controller: ScanController,
                    report: @escaping (String) -> Void) {
        Task {
            let problems = await controller.remove(targets, permanently: false).compactMap(\.problem)
            if let message = BulkDeletion.report(problems) { report(message) }
        }
    }
}

import Foundation

/// Explains the gap between what SpaceMatters scanned and the "used" space the OS
/// reports for a volume (finding J9 — "why doesn't this match Finder/df?").
///
/// Every figure is an honest best-effort. `unaccounted` is whatever's left after
/// the parts we can measure (another user's data, filesystem metadata, overhead).
/// When the scan alone already exceeds "used", that's the signature of attribution
/// mode counting hardlinks/clones several times — surfaced as `scanExceedsUsed`.
struct Reconciliation: Equatable {
    let volumeUsed: Int64        // total − available, the OS's "used"
    let scanned: Int64           // our measured on-disk total
    let trash: Int64             // ~/.Trash + this volume's .Trashes — the part of `scanned` sitting there
    let purgeable: Int64         // reclaimable: local snapshots, caches (Apple's estimate)
    let snapshotCount: Int       // local APFS / Time Machine snapshots
    let skippedPaths: Int64      // paths the scan couldn't read (permissions/errors)

    /// The trash folders are on the volume, so the scan already went through
    /// them: adding `trash` here would count it twice and hide as much of what
    /// is really unaccounted for. (Unreadable without Full Disk Access — for the
    /// scan and for this measure alike.)
    var accountedFor: Int64 { scanned + purgeable }
    var unaccounted: Int64 { max(0, volumeUsed - accountedFor) }
    var scanExceedsUsed: Bool { scanned > volumeUsed }

    /// Gather the breakdown: how full the volume says it is, a walk of its Trash
    /// and a question to `tmutil`. Cancelling ends the walk and the tool. Returns
    /// `nil` when the volume does not say, or takes too long to: its server may be
    /// gone.
    static func compute(volumeURL: URL, scannedPhysical: Int64, skippedPaths: Int64) async -> Reconciliation? {
        guard let space = await OwnThread.run("reconciliation", within: 10, { readSpace(of: volumeURL) }) ?? nil
        else { return nil }
        let stop = StopFlag()
        return await withTaskCancellationHandler {
            async let snapshots = snapshotCount(volumeURL: volumeURL)
            let trash = await OwnThread.run("reconciliation") { trashSize(volumeURL: volumeURL, stop: stop) }
            return Reconciliation(
                volumeUsed: space.used,
                scanned: scannedPhysical,
                trash: trash,
                purgeable: space.purgeable,
                snapshotCount: await snapshots,
                skippedPaths: skippedPaths
            )
        } onCancel: {
            stop.raise()
        }
    }

    private static func readSpace(of volumeURL: URL) -> (used: Int64, purgeable: Int64)? {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let vals = try? volumeURL.resourceValues(forKeys: keys),
              let totalCapacity = vals.volumeTotalCapacity else { return nil }
        let total = Int64(totalCapacity)
        let available = Int64(vals.volumeAvailableCapacity ?? 0)
        // NB: this key returns Int64? (the others are Int?).
        let importantAvailable: Int64 = vals.volumeAvailableCapacityForImportantUsage ?? available
        // Purgeable ≈ the extra room the OS could free for "important" use beyond
        // plain free space (local snapshots, caches).
        return (used: max(0, total - available), purgeable: max(0, importantAvailable - available))
    }

    private static func trashSize(volumeURL: URL, stop: StopFlag) -> Int64 {
        var total: Int64 = 0
        // `~/.Trash` lives on the home volume: attribute it to the reconciled
        // volume only when that's actually where home is — an external disk
        // would otherwise show the internal disk's trash as part of its own.
        var candidates = [volumeURL.appendingPathComponent(".Trashes/\(getuid())")]
        let home = FileManager.default.homeDirectoryForCurrentUser
        if sameVolume(home, volumeURL) {
            candidates.append(home.appendingPathComponent(".Trash"))
        }
        for dir in candidates {
            guard let e = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey],
                options: [], errorHandler: { _, _ in true }
            ) else { continue }
            for case let url as URL in e {
                if stop.isRaised { return total }
                let v = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
                total += Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? 0)
            }
        }
        return total
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let va = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let vb = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier else {
            return false
        }
        return va.isEqual(vb)
    }

    private static func snapshotCount(volumeURL: URL) async -> Int {
        let r = await ProcessRunner.run("/usr/bin/tmutil", ["listlocalsnapshots", volumeURL.path], timeout: 8)
        guard r.ok else { return 0 }
        return r.stdoutString.split(separator: "\n").filter { $0.contains("com.apple") }.count
    }
}

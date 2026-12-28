import Darwin
import Foundation

enum MountInfo {
    /// Every mount point, by the path a walk would meet it at: the data volume's
    /// own prefix is dropped, since `/Users` is how its folders are reached. Nil
    /// when macOS did not say.
    static func mountPoints() -> [String]? {
        mounted()?.map { reachable(path(of: $0)) }
    }

    /// `path` as a walk from `/` spells it.
    static func reachable(_ path: String) -> String {
        let data = "/System/Volumes/Data"
        return path.hasPrefix(data + "/") ? String(path.dropFirst(data.count)) : path
    }

    /// Mount points of non-local (network) filesystems. We skip these while
    /// traversing a local disk: they trigger the "network volume" TCC prompt,
    /// are slow, and don't represent the disk's own usage.
    static func networkMountPoints() -> Set<String> {
        Set((mounted() ?? []).filter { $0.f_flags & UInt32(MNT_LOCAL) == 0 }.map(path))
    }

    private static func path(of volume: statfs) -> String {
        withUnsafePointer(to: volume.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// The mount table, as the kernel remembers it (`MNT_NOWAIT`): no server is
    /// asked. Not through `getmntinfo`, whose one buffer is shared by the whole
    /// process: a scan and a cleanup ask at the same time.
    private static func mounted() -> [statfs]? {
        var room = Int(getfsstat(nil, 0, MNT_NOWAIT)) + 16
        while room > 16, room < 65_536 {
            var volumes = [statfs](repeating: statfs(), count: room)
            let count = Int(getfsstat(&volumes, Int32(room * MemoryLayout<statfs>.stride), MNT_NOWAIT))
            // Full to the brim may be cut short: something was mounted meanwhile.
            if count < room { return count > 0 ? Array(volumes.prefix(count)) : nil }
            room *= 2
        }
        return nil
    }
}

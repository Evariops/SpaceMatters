import Foundation
import AppKit
import DiskArbitration

/// A mounted, browsable volume the user can pick from the splash screen.
struct Volume: Identifiable, Hashable {
    let url: URL
    let name: String
    let total: Int64
    let available: Int64
    let isInternal: Bool
    let isRemovable: Bool
    let isRoot: Bool

    var id: URL { url }
    var used: Int64 { max(0, total - available) }
    var usedFraction: Double { total > 0 ? min(1, Double(used) / Double(total)) : 0 }

    var kindLabel: String {
        if isRemovable { return "External" }
        if isInternal { return "Internal" }
        return "Volume"
    }

    // MARK: Listing
    //
    // Everything here may wait for as long as a volume takes to answer — for ever,
    // on a share whose server is gone. Never call it on the main thread;
    // `SourceList` asks each volume on its own, with a limit.

    /// Every mounted, browsable volume with usable capacity.
    static func mounted() -> [Volume] { inOrder(mountPoints().compactMap(read)) }

    static func mountPoints() -> [URL] {
        FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                              options: [.skipHiddenVolumes]) ?? []
    }

    /// What one volume says of itself, or nil when it is not one to list: hidden,
    /// without a capacity, or a mounted disk image.
    static func read(_ url: URL) -> Volume? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeLocalizedNameKey,
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsInternalKey, .volumeIsRemovableKey,
            .volumeIsBrowsableKey, .volumeIsRootFileSystemKey,
        ]
        guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
        if v.volumeIsBrowsable == false { return nil }
        let total = Int64(v.volumeTotalCapacity ?? 0)
        if total <= 0 { return nil }
        if let session = DASessionCreate(kCFAllocatorDefault), isDiskImage(url, session: session) { return nil }
        return Volume(
            url: url,
            name: v.volumeLocalizedName ?? v.volumeName ?? url.lastPathComponent,
            total: total,
            available: Int64(v.volumeAvailableCapacity ?? 0),
            isInternal: v.volumeIsInternal ?? false,
            isRemovable: v.volumeIsRemovable ?? false,
            isRoot: v.volumeIsRootFileSystem ?? false
        )
    }

    /// The startup disk, then the internal ones, then the rest, largest first.
    static func inOrder(_ volumes: [Volume]) -> [Volume] {
        volumes.sorted { a, b in
            if a.isRoot != b.isRoot { return a.isRoot }
            if a.isInternal != b.isInternal { return a.isInternal }
            return a.total != b.total ? a.total > b.total : a.url.path < b.url.path
        }
    }

    /// True when the volume is backed by a mounted disk image (.dmg).
    /// There is no URLResourceKey for this; DiskArbitration reports such
    /// devices with the model "Disk Image".
    private static func isDiskImage(_ url: URL, session: DASession) -> Bool {
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let desc = DADiskCopyDescription(disk) as? [CFString: Any]
        else { return false }
        return desc[kDADiskDescriptionDeviceModelKey] as? String == "Disk Image"
    }
}

/// The Finder's icons for the volumes, each asked for once: a card is redrawn at
/// every move of the pointer over it, and the icon of a share comes from its
/// server.
@MainActor
enum VolumeIcon {
    private static var loaded: [URL: NSImage] = [:]

    static func cached(_ url: URL) -> NSImage? { loaded[url] }

    /// Nil when the volume does not answer.
    static func load(_ url: URL) async -> NSImage? {
        if let icon = loaded[url] { return icon }
        let found = await OwnThread.run("volumes", within: 3) {
            Handover(icon: NSWorkspace.shared.icon(forFile: url.path))
        }
        if let found { loaded[url] = found.icon }
        return found?.icon
    }

    /// The thread that made it keeps nothing of it.
    private struct Handover: @unchecked Sendable { let icon: NSImage }

    /// Another disk can come back under the same name.
    static func forget() { loaded = [:] }
}

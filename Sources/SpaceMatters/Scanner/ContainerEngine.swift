import Foundation

/// A reachable container engine. Unlike VM filesystem scans, the host `podman`/
/// `docker` CLI talks to the engine directly (no SSH), so queries are fast.
struct ContainerEngine: Identifiable {
    enum Kind: String { case podman = "Podman", docker = "Docker" }
    let kind: Kind
    let executable: String
    var id: String { kind.rawValue }
    var displayName: String { kind.rawValue }
}

// MARK: Domain model

struct CImage: Identifiable {

    /// Where the row's name came from, and therefore what the image *is*.
    ///
    /// An untagged image listed as `<none>` tells the user nothing, and on a
    /// machine that rebuilds the same tags all day there are hundreds of them —
    /// 200 of 227 here. But the engine does know what each one was: when a
    /// build or a pull moves a tag to a new image, the old one keeps the tag it
    /// used to carry in its `History`. Reading that turns an unreadable wall of
    /// `<none>` into "37 superseded builds of harness/runner-local:latest",
    /// which is both legible and the actual finding.
    enum Origin: Equatable {
        /// Carries a repository and tag right now.
        case tagged
        /// Untagged because a newer image took its tag. The name is that tag.
        case superseded
        /// A buildah/BuildKit scratch image from an interrupted or multi-stage
        /// build — never had a real tag and never will.
        case buildIntermediate
        /// No tag, but pulled by digest, so the repository is still known.
        case digest
        /// Identified only by its OCI labels (`image.title` / `image.source`).
        case labelled
        /// Nothing identifies it — the honest `<none>`.
        case anonymous

        /// Short badge shown beside the name, or nil when the name speaks for
        /// itself. This is the *reason* the row is not a normal tagged image;
        /// without it a resolved name would imply the tag still points here.
        var badge: String? {
            switch self {
            case .tagged: return nil
            case .superseded: return "superseded"
            case .buildIntermediate: return "build leftover"
            case .digest: return "untagged"
            case .labelled: return "untagged"
            case .anonymous: return "unidentified"
            }
        }
    }

    let id: String
    /// Best available identity: the tag it carries, else the tag it used to
    /// carry, else its repository or label. `<none>` only when nothing is known.
    let name: String
    let size: Int64
    let inUse: Bool
    let created: Date?
    var origin: Origin = .tagged
    /// Bytes only this image holds — what removing *this* row would free.
    ///
    /// `size` is the image's full extent including every layer it shares with
    /// others, so a list of them sums to far more than the disk holds: 100.8 GiB
    /// of rows against 17.3 GiB of actual images on this machine. Shown when the
    /// two diverge, because "265 MB" on a row that frees 6 KB is the single most
    /// misleading number in this view. Nil when the engine does not report it.
    var uniqueSize: Int64?

    var shortID: String { String(id.prefix(12)) }
    var dangling: Bool { origin != .tagged }
    /// True when `size` badly overstates what deleting this row frees.
    var sharesMostOfItsBytes: Bool {
        guard let uniqueSize, size > 0 else { return false }
        return Double(uniqueSize) / Double(size) < 0.5
    }
}

/// Images that resolve to the same identity — the tag they carry or used to.
///
/// One row per image is unreadable when a tag has been rebuilt forty times; one
/// row per identity says what is actually on the disk, and the images stay one
/// disclosure away.
struct CImageGroup: Identifiable {
    let name: String
    let images: [CImage]
    var id: String { name }

    /// Sum of the members' extents. Deliberately **not** presented as what
    /// removing the group frees, and there is no property here that claims to
    /// be: layers shared between the members belong to none of them
    /// individually, so the per-image unique sizes sum to far too little (0 B
    /// for a group of 38 rebuilds measured here) while this figure counts every
    /// shared layer once per member and so is far too much. The engine's own
    /// `system df` reclaimable, on the Images card, is the only honest total —
    /// inventing a per-group one would just be a third wrong number.
    var size: Int64 { images.reduce(0) { $0 + $1.size } }

    var unusedCount: Int { images.filter { !$0.inUse }.count }
    var supersededCount: Int { images.filter { $0.origin == .superseded }.count }
    /// A lone image needs no group wrapper — it renders as a plain row.
    var isSingle: Bool { images.count == 1 }

    /// True when the members are near-identical rebuilds: each holds almost
    /// nothing of its own, because they share their layers with each other.
    ///
    /// Worth saying out loud, because it changes the advice. Deleting old builds
    /// one at a time here frees nothing at all — only removing the whole set
    /// releases the layers underneath them.
    var layersMostlyShared: Bool {
        let measured = images.compactMap(\.uniqueSize)
        guard measured.count == images.count, images.count > 1, size > 0 else { return false }
        return Double(measured.reduce(0, +)) / Double(size) < 0.1
    }
}

struct CLayer: Identifiable, Equatable {
    let index: Int
    let size: Int64
    let command: String
    var id: Int { index }
}

struct CContainer: Identifiable {
    let id: String
    let name: String
    let image: String
    let status: String
    let size: Int64
    var shortID: String { String(id.prefix(12)) }
    var running: Bool { status.lowercased().contains("up") || status.lowercased() == "running" }
}

struct CVolume: Identifiable {
    let name: String
    let size: Int64
    let inUse: Bool
    var id: String { name }
}

/// The host-side disk image backing a Podman machine, and what it actually
/// occupies.
///
/// A Podman machine's disk is a sparse file: it declares its full configured
/// size and allocates blocks as the guest writes them. Deleting things inside
/// the guest frees guest space but leaves those host blocks allocated — which
/// is why a `system prune` that reclaims 15 GB inside can leave the `.raw`
/// exactly as large as before, and why the usual advice ("podman disks never
/// shrink, recreate the machine") gets written.
///
/// It is wrong: applehv's virtio-blk advertises discard, and Fedora CoreOS runs
/// `fstrim.timer` weekly. The blocks do come back — just up to a week late.
/// `ContainerActions.trim` is that timer, on demand.
struct CMachineDisk {
    let machine: String
    let imagePath: String
    /// Blocks actually allocated on the host (`st_blocks`) — what deleting the
    /// file would free, and the only number that moves when the guest is
    /// trimmed.
    let onDisk: Int64
    /// The size the guest sees, and the file's apparent length. Always ≥
    /// `onDisk`; quoting it as reclaimable is the classic sparse-file error.
    let apparent: Int64
}

/// A row of `system df` (authoritative sizes, deduped across shared layers).
struct CDFRow: Identifiable {
    let type: String
    let total: Int
    let active: Int
    let size: Int64
    let reclaimable: Int64
    var id: String { type }
}

// MARK: Detection

enum ContainerProbe {
    /// The engines that answer right now. One that is installed but not started
    /// is left out without a word — that is how most of them spend the day.
    static func detect(podman: String? = VMProbe.locate("podman"),
                       docker: String? = VMProbe.locate("docker")) async -> Found<ContainerEngine> {
        async let podmans = VMProbe.look(podman) { executable -> [ContainerEngine] in
            // A machine must be running for the CLI to connect.
            try await VMProbe.podmanMachines(executable).contains(where: \.running)
                ? [ContainerEngine(kind: .podman, executable: executable)] : []
        }
        // Docker (Desktop / colima-docker): reachable only when the daemon is up.
        async let dockers = VMProbe.look(docker) { executable -> [ContainerEngine] in
            try await dockerAnswers(executable) ? [ContainerEngine(kind: .docker, executable: executable)] : []
        }
        let (first, second) = await (podmans, dockers)
        return Found(items: first.items + second.items, problems: first.problems + second.problems)
    }

    /// `docker info` only prints a server version when the daemon answers.
    private static func dockerAnswers(_ executable: String) async throws -> Bool {
        do {
            let version = try await VMProbe.ask(executable, ["info", "--format", "{{.ServerVersion}}"], timeout: 8)
            return !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } catch let failure as ToolFailure where !failure.timedOut {
            return false
        }
    }
}

// MARK: Queries

/// The two engines answer the same commands with different shapes: Podman's
/// `--format json` is an API payload (`Id`, `RawSize`, byte counts), Docker's is
/// the table the CLI prints, one object per row (`ID`, `Size: "4.12GB"`,
/// `Containers: "2"`). Each has its own decoder below, pinned in tests against
/// recorded output: reading one with the other's keys does not fail, it yields
/// empty identifiers and zeroes.
enum ContainerQueries {
    struct Snapshot {
        var df: [CDFRow] = []
        var images: [CImage] = []
        var containers: [CContainer] = []
        var volumes: [CVolume] = []
        /// Podman only, and only when the image file can be located.
        var machineDisk: CMachineDisk?
        /// What the engine would not say while it answered the rest.
        var problems: [String] = []
    }

    /// Working out sizes takes the engine a while when it holds a lot.
    private static let sizing: TimeInterval = 60

    /// Everything the screen shows. `step` is told what is being asked, before it
    /// is asked.
    ///
    /// Throws when the engine cannot say what it holds, and at the first question
    /// left unanswered at its deadline: a wedged engine would sit out every one of
    /// the next ones too. Anything else it refuses is noted in `problems`, and the
    /// rest is still worth showing.
    static func fetchAll(_ engine: ContainerEngine,
                         step: @Sendable (String) async -> Void = { _ in }) async throws -> Snapshot {
        await step("Adding up disk usage…")
        var snapshot = Snapshot(df: try await df(engine))
        func ask<T>(_ label: String, _ what: String, otherwise fallback: T, _ query: () async throws -> T) async throws -> T {
            await step(label)
            do {
                return try await query()
            } catch let failure as ToolFailure where !failure.timedOut {
                snapshot.problems.append("\(what): \(failure.message)")
                return fallback
            }
        }
        switch engine.kind {
        case .podman:
            // The verbose table is the only place the engine says what each
            // image holds alone, and what each volume weighs. It refuses
            // `--format json` alongside, hence the parsing.
            let table = try await ask("Measuring images and volumes…", "Image and volume sizes", otherwise: "") {
                try await VMProbe.ask(engine.executable, ["system", "df", "-v"], timeout: sizing)
            }
            await step("Listing images…")
            snapshot.images = podmanImages(try await rows(engine, ["images", "--format", "json"]),
                                           unique: parseUniqueSizes(table))
            snapshot.containers = try await ask("Listing containers…", "Containers", otherwise: []) {
                podmanContainers(try await rows(engine, ["ps", "-a", "--size", "--format", "json"], timeout: sizing))
            }
            snapshot.volumes = try await ask("Listing volumes…", "Volumes", otherwise: []) {
                podmanVolumes(try await rows(engine, ["volume", "ls", "--format", "json"]),
                              usage: parseVolumeUsage(table))
            }
            snapshot.machineDisk = try await ask("Locating the machine’s disk…", "The machine’s disk", otherwise: nil) {
                try await machineDisk(engine)
            }
        case .docker:
            // One call for all three: `images`, `ps` and `volume ls` leave the
            // columns that matter here at "N/A".
            await step("Listing images, containers and volumes…")
            let json = try await VMProbe.ask(
                engine.executable, ["system", "df", "-v", "--format", "json"], timeout: sizing)
            guard isJSONObject(json) else { throw VMProbe.unreadable(engine.executable, json) }
            let usage = parseDockerUsage(json)
            snapshot.images = usage.images
            snapshot.containers = usage.containers
            snapshot.volumes = usage.volumes
        }
        return snapshot
    }

    /// The running machine's disk image, measured on the host.
    ///
    /// Podman does not report the image path, so it is derived from the one
    /// machine path it does report — `SSHConfig.IdentityPath`, which sits in the
    /// machine root next to the per-provider directories. The file is then found
    /// by name rather than by guessing the provider and the architecture suffix.
    /// Nothing here is fatal: no path found simply means no reclaim row.
    static func machineDisk(_ engine: ContainerEngine) async throws -> CMachineDisk? {
        guard engine.kind == .podman else { return nil }
        let machines = try await rows(engine, ["machine", "inspect"])
        guard let machine = machines.first(where: { ($0["State"] as? String) == "running" }),
              let name = machine["Name"] as? String,
              let ssh = machine["SSHConfig"] as? [String: Any],
              let identity = ssh["IdentityPath"] as? String
        else { return nil }

        let machineRoot = (identity as NSString).deletingLastPathComponent
        guard let path = findDiskImage(machineRoot: machineRoot, name: name) else { return nil }
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return CMachineDisk(machine: name, imagePath: path,
                            onDisk: Int64(st.st_blocks) * 512, apparent: Int64(st.st_size))
    }

    /// `<machineRoot>/<provider>/<name>*.raw`. Internal for tests — the layout
    /// is podman's, not ours, and a provider rename must fail loudly in CI
    /// rather than quietly drop the reclaim row.
    static func findDiskImage(machineRoot: String, name: String,
                              fm: FileManager = .default) -> String? {
        guard let providers = try? fm.contentsOfDirectory(atPath: machineRoot) else { return nil }
        for provider in providers {
            let dir = machineRoot + "/" + provider
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            if let image = entries.first(where: { $0.hasPrefix(name) && $0.hasSuffix(".raw") }) {
                return dir + "/" + image
            }
        }
        return nil
    }

    static func df(_ engine: ContainerEngine) async throws -> [CDFRow] {
        dfRows(try await rows(engine, ["system", "df", "--format", "json"], timeout: sizing))
    }

    /// Raw byte counts where the engine gives them (Podman), the printed figure
    /// otherwise: Docker's `Reclaimable` reads "4.403GB (51%)".
    static func dfRows(_ rows: [[String: Any]]) -> [CDFRow] {
        rows.map { m in
            CDFRow(
                type: m["Type"] as? String ?? "",
                total: int(m["TotalCount"]) ?? int(m["Total"]) ?? 0,
                active: int(m["Active"]) ?? 0,
                size: int64(m["RawSize"] ?? m["Size"]),
                reclaimable: int64(m["RawReclaimable"] ?? m["Reclaimable"])
            )
        }
    }

    static func podmanImages(_ rows: [[String: Any]], unique: [String: Int64] = [:]) -> [CImage] {
        rows.map { m in
            let id = m["Id"] as? String ?? ""
            let (name, origin) = identify(m)
            return CImage(
                id: id,
                name: name,
                size: int64(m["Size"]),
                inUse: (int(m["Containers"]) ?? 0) > 0,
                created: date(m["Created"]),
                origin: origin,
                uniqueSize: unique[String(id.prefix(12))]
            )
        }
    }

    /// Docker's `system df -v --format json`: one object holding three lists.
    static func parseDockerUsage(_ json: String)
        -> (images: [CImage], containers: [CContainer], volumes: [CVolume]) {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return ([], [], []) }
        func rows(_ key: String) -> [[String: Any]] { root[key] as? [[String: Any]] ?? [] }

        // Docker prints one row per *tag*, so an image tagged twice comes twice
        // under the same id. It is one image on disk: keep the first name.
        var seen: Set<String> = []
        let images = rows("Images").compactMap { m -> CImage? in
            let id = bareID(m["ID"])
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            let (name, origin) = identify(m)
            return CImage(
                id: id, name: name, size: int64(m["Size"]),
                inUse: (int(m["Containers"]) ?? 0) > 0,
                created: printedDate(m["CreatedAt"]),
                origin: origin,
                uniqueSize: (m["UniqueSize"] as? String).flatMap(knownSize))
        }
        let containers = rows("Containers").map { m in
            CContainer(
                id: bareID(m["ID"]),
                name: m["Names"] as? String ?? "",
                image: m["Image"] as? String ?? "",
                status: (m["Status"] as? String) ?? (m["State"] as? String ?? ""),
                size: int64(m["Size"]))
        }
        let volumes = rows("Volumes").map { m in
            // Links that cannot be read are not "none": call it in use.
            CVolume(name: m["Name"] as? String ?? "", size: int64(m["Size"]),
                    inUse: int(m["Links"]).map { $0 > 0 } ?? true)
        }
        return (images, containers, volumes)
    }

    /// `sha256:2534…` → `2534…`: the form every command takes and the rows show.
    private static func bareID(_ value: Any?) -> String {
        let id = value as? String ?? ""
        return id.hasPrefix("sha256:") ? String(id.dropFirst(7)) : id
    }

    /// The best name for an image, and where that name came from.
    ///
    /// Tried in descending order of how firmly the name still applies: a live
    /// tag, then a repository known by digest, then the tag the image used to
    /// carry before something newer took it, then whatever its OCI labels
    /// declare. Internal so the ladder can be pinned in tests against real
    /// engine payloads — every rung below the first is inference, and inference
    /// presented as an image's name has to be right.
    static func identify(_ m: [String: Any]) -> (name: String, origin: CImage.Origin) {
        let names = ((m["Names"] as? [String]) ?? (m["RepoTags"] as? [String]) ?? [])
            .filter { !$0.hasSuffix(":<none>") && $0 != "<none>" }
        if let tag = names.first {
            // An image pulled by digest is named `repo@sha256:<64 hex>`. That is
            // its real name, but 71 characters of hash crowds every other row
            // off the line and distinguishes nothing — the repository plus a
            // badge says the same thing legibly.
            if let repo = tag.components(separatedBy: "@sha256:").first, repo != tag, !repo.isEmpty {
                return (repo, .digest)
            }
            return (tag, .tagged)
        }

        // Docker's flat form: separate Repository/Tag columns. A tag is a tag;
        // a repository without one was pulled by digest.
        if let repo = m["Repository"] as? String, repo != "<none>", !repo.isEmpty {
            let tag = m["Tag"] as? String ?? ""
            return tag.isEmpty || tag == "<none>" ? (repo, .digest) : ("\(repo):\(tag)", .tagged)
        }
        if let digests = m["RepoDigests"] as? [String],
           let repo = digests.first?.components(separatedBy: "@").first, !repo.isEmpty {
            return (repo, .digest)
        }
        // `History` holds the names this image has answered to. For an untagged
        // image the last one is the tag it lost.
        if let history = m["History"] as? [String], let previous = history.last, !previous.isEmpty {
            return isBuildIntermediate(previous)
                ? ("build leftover", .buildIntermediate)
                : (previous, .superseded)
        }
        if let labels = m["Labels"] as? [String: String] {
            for key in ["org.opencontainers.image.title", "org.opencontainers.image.source"] {
                if let value = labels[key], !value.isEmpty { return (value, .labelled) }
            }
        }
        return ("<none>", .anonymous)
    }

    /// A buildah scratch name: `docker.io/library/<64 hex>-tmp:latest`. It is a
    /// former name like any other, but naming the row after it would invent a
    /// repository that never existed. Internal for tests.
    static func isBuildIntermediate(_ name: String) -> Bool {
        let repo = name.components(separatedBy: ":").first ?? name
        guard let last = repo.components(separatedBy: "/").last, last.hasSuffix("-tmp") else {
            return false
        }
        let stem = last.dropLast(4)
        return stem.count >= 12 && stem.allSatisfy(\.isHexDigit)
    }

    /// Short image id → bytes only that image holds.
    ///
    /// Read from `podman system df -v`, from both ends rather than by column: the first three fields
    /// (repository, tag, id) and the last four (size, shared, unique,
    /// containers) are single tokens, while CREATED in between is a human
    /// duration of unpredictable width ("3 weeks", "About a minute"). Any line
    /// that does not fit is skipped — a missing unique size costs a hint, a
    /// misparsed one would misreport what a deletion frees.
    ///
    /// Internal for tests — the format is podman's and can change under us.
    static func parseUniqueSizes(_ output: String) -> [String: Int64] {
        var result: [String: Int64] = [:]
        var inImages = false
        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            if text.contains("space usage:") {
                inImages = text.lowercased().hasPrefix("images")
                continue
            }
            guard inImages else { continue }
            let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 8, fields[0] != "REPOSITORY" else { continue }
            let id = fields[2]
            guard id.count >= 12, id.allSatisfy(\.isHexDigit) else { continue }
            result[id] = parseHumanSize(fields[fields.count - 2])
        }
        return result
    }

    /// Volume name → how many containers use it, and its size. The last section
    /// of the same table; `podman volume ls` reports neither.
    static func parseVolumeUsage(_ output: String) -> [String: (links: Int, size: Int64)] {
        var result: [String: (links: Int, size: Int64)] = [:]
        var inVolumes = false
        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            if text.contains("space usage:") {
                inVolumes = text.lowercased().contains("volumes")
                continue
            }
            let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
            // The header ("VOLUME NAME  LINKS  SIZE") has no number where every
            // row has its link count.
            guard inVolumes, fields.count == 3, let links = Int(fields[1]) else { continue }
            result[fields[0]] = (links, parseHumanSize(fields[2]))
        }
        return result
    }

    static func podmanContainers(_ rows: [[String: Any]]) -> [CContainer] {
        rows.map { m in
            // `rwSize` is the container's own layer, what removing it frees;
            // `rootFsSize` is its image all over again.
            let size = m["Size"] as? [String: Any]
            return CContainer(
                id: m["Id"] as? String ?? "",
                name: (m["Names"] as? [String])?.first ?? "",
                image: m["Image"] as? String ?? "",
                status: (m["Status"] as? String) ?? (m["State"] as? String ?? ""),
                size: int64(size?["rwSize"])
            )
        }
    }

    static func podmanVolumes(_ rows: [[String: Any]],
                              usage: [String: (links: Int, size: Int64)]) -> [CVolume] {
        rows.map { m in
            let name = m["Name"] as? String ?? ""
            return CVolume(name: name, size: usage[name]?.size ?? 0,
                           inUse: usage[name].map { $0.links > 0 } ?? true)
        }
    }

    /// An image's layers (size + the build command that created it), bottom→top.
    static func history(_ engine: ContainerEngine, imageID: String) async throws -> [CLayer] {
        // Docker cuts the commands and rounds the sizes unless told not to.
        let exact = engine.kind == .docker ? ["--no-trunc", "--human=false"] : []
        let layers = try await rows(engine, ["history"] + exact + [imageID, "--format", "json"])
        return layers.reversed().enumerated().map { idx, m in
            CLayer(index: idx, size: int64(m["size"] ?? m["Size"]), command: cleanCommand(m["CreatedBy"] as? String ?? ""))
        }
    }

    /// Internal (not private) so tests can pin the layer-command cleanup.
    static func cleanCommand(_ raw: String) -> String {
        var s = raw
        // Strip the buildkit/buildah arg prefix like "|3 KEY=v ... /bin/sh -c ".
        if let range = s.range(of: "/bin/sh -c ") { s = String(s[range.upperBound...]) }
        if s.hasPrefix("#(nop) ") { s = String(s.dropFirst(7)) }
        if s.hasSuffix("# buildkit") { s = String(s.dropLast(10)) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: helpers

    private static func rows(_ engine: ContainerEngine, _ args: [String],
                             timeout: TimeInterval = 20) async throws -> [[String: Any]] {
        let json = try await VMProbe.ask(engine.executable, args, timeout: timeout)
        guard let rows = parseRows(json) else { throw VMProbe.unreadable(engine.executable, json) }
        return rows
    }

    /// The rows of a `--format json` answer. None is an answer (`[]`, or the
    /// `null` Go prints for a list it never filled); nothing readable is not.
    static func parseRows(_ json: String) -> [[String: Any]]? {
        if ["[]", "null"].contains(json.trimmingCharacters(in: .whitespacesAndNewlines)) { return [] }
        return parseJSONArray(json)
    }

    private static func isJSONObject(_ json: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) is [String: Any]
    }

    /// Parse `--format json` output: a JSON array, or JSONL (one object per
    /// line — some podman/docker commands emit that). Internal for tests.
    static func parseJSONArray(_ json: String) -> [[String: Any]]? {
        guard let data = json.data(using: .utf8) else { return nil }
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] { return arr }
        var out: [[String: Any]] = []
        for line in json.split(whereSeparator: \.isNewline) {
            if let d = line.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                out.append(obj)
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func int(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func int64(_ value: Any?) -> Int64 {
        if let i = value as? Int64 { return i }
        if let i = value as? Int { return Int64(i) }
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String {
            if let plain = Int64(s) { return plain }
            // Docker reports sizes as "1.2GB", "0B", and adds what the figure is
            // out of: "4.403GB (51%)", "3.15MB (virtual 3.15GB)".
            return parseHumanSize(s.components(separatedBy: " (").first ?? s)
        }
        return 0
    }

    /// Parse a docker-style human size ("1.2GB", "512MB", "0B") to bytes. Decimal
    /// units, matching docker's own output. Returns 0 for anything unrecognised.
    /// Internal (not private) so tests can pin it — it drives the Reclaim button.
    static func parseHumanSize(_ raw: String) -> Int64 { knownSize(raw) ?? 0 }

    /// Same, telling "0B" from a figure the engine did not give ("N/A").
    private static func knownSize(_ raw: String) -> Int64? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        let units: [(String, Double)] = [
            ("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1),
        ]
        for (suffix, mult) in units where s.hasSuffix(suffix) {
            let num = s.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            if let v = Double(num) { return Int64(clamping: (v * mult).rounded()) }
        }
        return nil
    }

    /// "2026-12-16 03:08:47 +0000 UTC" — Go's layout, whose zone name repeats
    /// the offset and is not one `DateFormatter` always knows.
    static func printedDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.date(from: text.split(separator: " ").prefix(3).joined(separator: " "))
    }

    private static func date(_ value: Any?) -> Date? {
        if let secs = int(value), secs > 0 { return Date(timeIntervalSince1970: TimeInterval(secs)) }
        return nil
    }
}

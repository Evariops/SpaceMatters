import Foundation

struct K8sContext: Identifiable {
    let name: String
    let isCurrent: Bool
    var id: String { name }
}

struct PVCInfo: Identifiable, Equatable {
    let namespace: String
    let name: String
    let capacity: Int64        // provisioned (status.capacity, else requested)
    var used: Int64?           // live, from kubelet stats (nil if unavailable)
    let accessModes: [String]
    let storageClass: String
    let phase: String          // Bound / Pending / Lost
    let volumeName: String?

    var id: String { namespace + "/" + name }
    var usageFraction: Double? {
        guard let used, capacity > 0 else { return nil }
        return min(1, Double(used) / Double(capacity))
    }
    /// Compact access-mode label: RWO / RWX / ROX.
    var accessShort: String {
        accessModes.map {
            switch $0 {
            case "ReadWriteOnce": return "RWO"
            case "ReadWriteMany": return "RWX"
            case "ReadOnlyMany": return "ROX"
            case "ReadWriteOncePod": return "RWOP"
            default: return $0
            }
        }.joined(separator: "/")
    }
}

struct PVInfo: Identifiable {
    let name: String
    let capacity: Int64
    let status: String         // Bound / Available / Released / Failed
    let storageClass: String
    let reclaimPolicy: String
    let claim: String?
    var id: String { name }
    var reclaimable: Bool { status == "Released" || status == "Available" }
}

struct PodInfo {
    let namespace: String
    let name: String
    let pvcNames: [String]   // PVCs this pod mounts
}

enum K8sProbe {
    static func contexts(kubectl: String? = VMProbe.locate("kubectl")) async -> Found<K8sContext> {
        await VMProbe.look(kubectl) { kubectl in
            let list = try await VMProbe.ask(kubectl, ["config", "get-contexts", "-o", "name"])
            // No current context is a normal state, and `kubectl` calls it an error.
            let current = (try? await VMProbe.ask(kubectl, ["config", "current-context"]))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return list.split(whereSeparator: \.isNewline).map {
                let name = String($0)
                return K8sContext(name: name, isCurrent: name == current)
            }
        }
    }
}

/// Everything about a cluster's volumes in one go, for the places that show it
/// all at once (the terminal, `--k8s`). The window goes step by step instead.
struct K8sVolumes: Sendable {
    var pvcs: [PVCInfo] = []
    var pods: [PodInfo] = []
    var pvs: [PVInfo] = []
    /// What the cluster would not say, while it answered the rest.
    var problems: [String] = []

    /// Throws when the claims themselves cannot be listed. After them, the first
    /// question left unanswered at its deadline is the last one asked.
    static func read(context: String, kubectl: String? = VMProbe.locate("kubectl")) async throws -> K8sVolumes {
        var out = K8sVolumes(pvcs: try await K8sQueries.pvcs(context: context, kubectl: kubectl))
        do {
            func ask<T>(_ what: String, _ query: () async throws -> [T]) async throws -> [T] {
                do { return try await query() } catch {
                    out.problems.append("\(what): \(VMProbe.reason(error))")
                    if (error as? ToolFailure)?.timedOut != false { throw error }
                    return []
                }
            }
            out.pods = try await ask("Pods") { try await K8sQueries.pods(context: context, kubectl: kubectl) }
            out.pvs = try await ask("Released volumes") { try await K8sQueries.pvs(context: context, kubectl: kubectl) }
            let nodes = try await ask("Live usage") { try await K8sQueries.nodeNames(context: context, kubectl: kubectl) }
            let (usage, problem) = await K8sQueries.usage(of: nodes, context: context, kubectl: kubectl) { _ in }
            out.pvcs = out.pvcs.map { var pvc = $0; pvc.used = usage[pvc.id]; return pvc }
            if let problem { out.problems.append(problem) }
        } catch { /* already in `problems` */ }
        return out
    }
}

/// Granular queries so the controller can fill the UI progressively (PVCs first,
/// then pods, then live usage node-by-node) rather than blocking on one call.
/// Each throws a `ToolFailure` when the cluster does not answer: an empty list
/// always means that it did, and has none.
enum K8sQueries {
    static func pvcs(context: String, kubectl: String? = VMProbe.locate("kubectl")) async throws -> [PVCInfo] {
        try await items(kubectl, context, ["get", "pvc", "-A", "-o", "json"]).map { item in
            let meta = item["metadata"] as? [String: Any] ?? [:]
            let spec = item["spec"] as? [String: Any] ?? [:]
            let status = item["status"] as? [String: Any] ?? [:]
            let capStr = (status["capacity"] as? [String: Any])?["storage"] as? String
            let reqStr = ((spec["resources"] as? [String: Any])?["requests"] as? [String: Any])?["storage"] as? String
            return PVCInfo(
                namespace: meta["namespace"] as? String ?? "",
                name: meta["name"] as? String ?? "",
                capacity: parseQuantity(capStr ?? reqStr),
                used: nil,
                accessModes: spec["accessModes"] as? [String] ?? [],
                storageClass: spec["storageClassName"] as? String ?? "—",
                phase: status["phase"] as? String ?? "?",
                volumeName: spec["volumeName"] as? String
            )
        }
    }

    /// The pods that mount a volume claim.
    static func pods(context: String, kubectl: String? = VMProbe.locate("kubectl")) async throws -> [PodInfo] {
        var pods: [PodInfo] = []
        for item in try await items(kubectl, context, ["get", "pods", "-A", "-o", "json"]) {
            let meta = item["metadata"] as? [String: Any] ?? [:]
            let spec = item["spec"] as? [String: Any] ?? [:]
            let volumes = spec["volumes"] as? [[String: Any]] ?? []
            let claims = volumes.compactMap { ($0["persistentVolumeClaim"] as? [String: Any])?["claimName"] as? String }
            guard !claims.isEmpty else { continue }
            pods.append(PodInfo(
                namespace: meta["namespace"] as? String ?? "",
                name: meta["name"] as? String ?? "",
                pvcNames: claims
            ))
        }
        return pods
    }

    static func pvs(context: String, kubectl: String? = VMProbe.locate("kubectl")) async throws -> [PVInfo] {
        try await items(kubectl, context, ["get", "pv", "-o", "json"]).map { item in
            let meta = item["metadata"] as? [String: Any] ?? [:]
            let spec = item["spec"] as? [String: Any] ?? [:]
            let status = item["status"] as? [String: Any] ?? [:]
            let capStr = (spec["capacity"] as? [String: Any])?["storage"] as? String
            let claimRef = spec["claimRef"] as? [String: Any]
            let claim = claimRef.map { "\($0["namespace"] as? String ?? "")/\($0["name"] as? String ?? "")" }
            return PVInfo(
                name: meta["name"] as? String ?? "",
                capacity: parseQuantity(capStr),
                status: status["phase"] as? String ?? "?",
                storageClass: spec["storageClassName"] as? String ?? "—",
                reclaimPolicy: spec["persistentVolumeReclaimPolicy"] as? String ?? "—",
                claim: claim
            )
        }
    }

    static func nodeNames(context: String, kubectl: String? = VMProbe.locate("kubectl")) async throws -> [String] {
        try await items(kubectl, context, ["get", "nodes", "-o", "json"])
            .compactMap { ($0["metadata"] as? [String: Any])?["name"] as? String }
    }

    /// Live used bytes per PVC reported by one node's kubelet stats. A shorter
    /// deadline than the rest, so one dead kubelet can't stall the others.
    static func nodeUsage(context: String, node: String,
                          kubectl: String? = VMProbe.locate("kubectl")) async throws -> [String: Int64] {
        guard let kubectl else { throw missing }
        return parseNodeUsage(try await VMProbe.ask(
            kubectl, ["--context", context, "get", "--raw", rawPath(node)], timeout: 10))
    }

    /// What every node reports, a few at a time (kubelets tolerate it): a
    /// 50-node cluster answers in seconds, not ~half a minute, and a dead node
    /// times out in its slot instead of stalling the whole line. `progress` gets
    /// each node's share as it comes in, empty for one that would not say.
    ///
    /// Also returns what kept nodes from answering, if anything did.
    static func usage(of nodes: [String], context: String, kubectl: String?,
                      progress: ([String: Int64]) async -> Void) async -> (used: [String: Int64], problem: String?) {
        let maxInFlight = 6
        var used: [String: Int64] = [:]
        var asked = 0, silent = 0, timeouts = 0
        var firstFailure: Error?
        await withTaskGroup(of: Result<[String: Int64], Error>.self) { group in
            func add(_ node: String) {
                group.addTask {
                    do {
                        return .success(try await nodeUsage(context: context, node: node, kubectl: kubectl))
                    } catch { return .failure(error) }
                }
            }
            var next = nodes.makeIterator()
            for _ in 0..<maxInFlight { if let node = next.next() { add(node) } }
            while let result = await group.next() {
                asked += 1
                switch result {
                case .success(let usage):
                    used.merge(usage) { _, new in new }
                    await progress(usage)
                case .failure(let error):
                    silent += 1
                    if (error as? ToolFailure)?.timedOut == true { timeouts += 1 }
                    if firstFailure == nil { firstFailure = error }
                    await progress([:])
                }
                // Not one node in a whole round: it is the way to them that is
                // down, and every other one would sit out its deadline too.
                if Task.isCancelled || timeouts >= maxInFlight && silent == asked {
                    group.cancelAll()
                    return
                }
                if let node = next.next() { add(node) }
            }
        }
        guard let firstFailure else { return (used, nil) }
        let which = silent == asked ? "no node reported it" : "\(silent) of \(nodes.count) nodes did not report"
        return (used, "Live usage: \(which) — \(VMProbe.reason(firstFailure))")
    }

    private static func rawPath(_ node: String) -> String { "/api/v1/nodes/\(node)/proxy/stats/summary" }

    /// Internal (not private) so tests can pin the kubelet stats shape.
    static func parseNodeUsage(_ raw: String) -> [String: Int64] {
        guard let data = raw.data(using: .utf8),
              let summary = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pods = summary["pods"] as? [[String: Any]] else { return [:] }
        var usage: [String: Int64] = [:]
        for pod in pods {
            for vol in (pod["volume"] as? [[String: Any]]) ?? [] {
                guard let ref = vol["pvcRef"] as? [String: Any],
                      let ns = ref["namespace"] as? String,
                      let name = ref["name"] as? String else { continue }
                usage["\(ns)/\(name)"] = int64(vol["usedBytes"])
            }
        }
        return usage
    }

    // MARK: helpers

    private static let missing = ToolFailure(message: "kubectl was not found on this Mac")

    private static func items(_ kubectl: String?, _ context: String, _ args: [String]) async throws -> [[String: Any]] {
        guard let kubectl else { throw missing }
        let json = try await VMProbe.ask(kubectl, ["--context", context] + args)
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let items = object["items"] as? [[String: Any]] else { throw VMProbe.unreadable(kubectl, json) }
        return items
    }

    private static func int64(_ value: Any?) -> Int64 {
        if let i = value as? Int64 { return i }
        if let i = value as? Int { return Int64(i) }
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) ?? 0 }
        return 0
    }

    /// Parse a Kubernetes resource quantity ("8Gi", "100Mi", "1Ti", "500M") →
    /// bytes. All of the API's suffixes, down to "m": it is what a computed size
    /// is written with ("8589934592000m").
    static func parseQuantity(_ value: String?) -> Int64 {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return 0 }
        let units: [(String, Double)] = [
            ("Ki", 1024), ("Mi", 1_048_576), ("Gi", 1_073_741_824),
            ("Ti", 1_099_511_627_776), ("Pi", 1_125_899_906_842_624),
            ("Ei", 1_152_921_504_606_846_976),
            ("k", 1e3), ("K", 1e3), ("M", 1e6), ("G", 1e9), ("T", 1e12), ("P", 1e15), ("E", 1e18),
            ("m", 1e-3), ("u", 1e-6), ("n", 1e-9),
        ]
        for (suffix, mult) in units where raw.hasSuffix(suffix) {
            let number = Double(raw.dropLast(suffix.count)) ?? 0
            return Int64(clamping: (number * mult).rounded())
        }
        return Int64(clamping: Double(raw) ?? 0)
    }
}

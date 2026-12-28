import Testing
import Foundation
@testable import SpaceMatters

/// A stand-in for `docker`, `podman` or `kubectl`: a script that answers per
/// command line and writes down what it was asked.
struct FakeTool {
    let folder: URL
    let path: String

    init(_ name: String, _ script: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sm-tool-\(UUID().uuidString)")
        path = folder.appendingPathComponent(name).path
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try say(script)
    }

    /// Change what it answers from here on.
    func say(_ script: String) throws {
        let text = "#!/bin/sh\ncd '\(folder.path)'\necho \"$*\" >> asked\ncase \"$*\" in\n\(script)\nesac\n"
        let draft = path + ".new"
        try text.write(toFile: draft, atomically: false, encoding: .utf8)
        #expect(chmod(draft, 0o755) == 0)
        #expect(rename(draft, path) == 0)
    }

    var asked: [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("asked"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
    func has(_ file: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path)
    }
    func touch(_ file: String) { try? Data().write(to: folder.appendingPathComponent(file)) }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// The container and Kubernetes screens are only as good as the tools behind
/// them, and those fail in every way there is. Whatever happens, the screen says
/// what: an empty list always means "there are none".
@MainActor
@Suite struct ToolAnswerTests {

    // MARK: Reading an answer

    @Test func aFailureNamesTheToolAndItsReason() throws {
        func outcome(_ stderr: String, code: Int32 = 1, timedOut: Bool = false, incomplete: Bool = false) -> ToolFailure? {
            let result = ProcessResult(stdout: Data(), stderr: Data(stderr.utf8), exitCode: code,
                                       timedOut: timedOut, incomplete: incomplete)
            do { _ = try result.answer(from: "/opt/bin/kubectl", within: 20); return nil } catch { return error as? ToolFailure }
        }
        // kubectl logs its retries first; the sentence for people comes last.
        let refused = "E1228 14:03:11.123456    4242 memcache.go:265] couldn't get current server API group list\n"
            + "The connection to the server 10.0.0.1:6443 was refused\n"
        #expect(outcome(refused)?.message
                == "kubectl failed (exit 1): The connection to the server 10.0.0.1:6443 was refused")
        #expect(outcome("")?.message == "kubectl failed (exit 1)")
        #expect(outcome("", code: 15, timedOut: true) == ToolFailure(
            message: "kubectl did not answer within 20 seconds", timedOut: true))
        #expect(outcome("", code: 0, incomplete: true)?.message == "kubectl’s answer was cut short")
        #expect(outcome("no such file", code: -1)?.message == "kubectl could not be started: no such file")
        #expect(outcome("warning: old", code: 0) == nil)
    }

    @Test func noRowsIsAnAnswerAndSilenceIsNot() {
        #expect(ContainerQueries.parseRows("[]\n")?.isEmpty == true)
        #expect(ContainerQueries.parseRows("null\n")?.isEmpty == true)
        #expect(ContainerQueries.parseRows("{\"ID\":\"a\"}\n")?.count == 1)
        #expect(ContainerQueries.parseRows("") == nil)
        #expect(ContainerQueries.parseRows("json\njson\n") == nil) // docker before it knew `--format json`
    }

    // MARK: Containers

    private static let docker = """
    "system df --format json")
      printf '%s\\n' '{"Type":"Images","TotalCount":"2","Active":"1","Size":"3GB","Reclaimable":"1GB (33%)"}' ;;
    "system df -v --format json")
      printf '%s\\n' '{"Images":[{"ID":"sha256:aaaaaaaaaaaaaaaa","Repository":"app","Tag":"1","Size":"2GB","Containers":"1"},{"ID":"sha256:bbbbbbbbbbbbbbbb","Repository":"old","Tag":"1","Size":"1GB","Containers":"0"}],"Containers":[{"ID":"c1","Names":"web","Image":"app:1","Status":"Up 2 hours","Size":"0B"}],"Volumes":[{"Name":"data","Size":"5GB","Links":"1"},{"Name":"left","Size":"1GB","Links":"0"}]}' ;;
    """
    /// The same engine once `old:1` is gone.
    private static let pruned = """
    "system df --format json")
      printf '%s\\n' '{"Type":"Images","TotalCount":"1","Active":"1","Size":"2GB","Reclaimable":"0B"}' ;;
    "system df -v --format json")
      printf '%s\\n' '{"Images":[{"ID":"sha256:aaaaaaaaaaaaaaaa","Repository":"app","Tag":"1","Size":"2GB","Containers":"1"}],"Containers":[],"Volumes":[]}' ;;
    """

    private func engine(_ tool: FakeTool, _ kind: ContainerEngine.Kind = .docker) -> ContainerEngine {
        ContainerEngine(kind: kind, executable: tool.path)
    }

    @Test func anEngineThatRefusesSaysWhyAndCanBeAskedAgain() async throws {
        let tool = try FakeTool("docker", "*) echo 'Cannot connect to the Docker daemon.' >&2; exit 1 ;;")
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(c.state == .loading)
        #expect(await waitOnMain(timeout: 20) { c.state != .loading })
        #expect(c.state == .failed("docker failed (exit 1): Cannot connect to the Docker daemon."))
        #expect(!c.hasContent)
        #expect(tool.asked.count == 1)

        try tool.say(Self.docker)
        c.refresh()
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.images.map(\.name) == ["app:1", "old:1"])
        #expect(c.unusedVolumes.map(\.name) == ["left"])
        #expect(c.problems.isEmpty)
    }

    /// A wedged engine leaves every question unanswered: the first one is enough.
    @Test func aSilentEngineIsAskedOnce() async throws {
        let tool = try FakeTool("podman", "*) exec sleep 60 ;;")
        defer { tool.remove() }
        let c = ContainerController()
        VMProbe.$longestWait.withValue(1) { c.load(engine: engine(tool, .podman)) }
        #expect(await waitOnMain(timeout: 20) { c.state != .loading })
        #expect(c.state == .failed("podman did not answer within 1 second"))
        #expect(tool.asked == ["system df --format json"])
    }

    /// Podman answers piecemeal: what it refuses is named, the rest is shown.
    @Test func whatAnEngineRefusesIsNamedBesideTheRest() async throws {
        let tool = try FakeTool("podman", """
        "system df --format json") echo '[{"Type":"Images","Total":1,"Active":1,"RawSize":10,"RawReclaimable":0}]' ;;
        "images --format json") echo '[{"Id":"aaaaaaaaaaaaaaaa","Names":["app:1"],"Size":10,"Containers":1}]' ;;
        "volume ls --format json") echo 'permission denied' >&2; exit 125 ;;
        "machine inspect") echo '[]' ;;
        *) echo '[]' ;;
        """)
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool, .podman))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.images.count == 1)
        #expect(c.problems == ["Volumes: podman failed (exit 125): permission denied"])
    }

    /// Stop ends the tool itself, not just the wait for it.
    @Test func aLoadCanBeStopped() async throws {
        let tool = try FakeTool("docker", "*) trap ': > ended; exit 1' TERM; : > started; while :; do sleep 0.1; done ;;")
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { tool.has("started") && c.step != nil })
        c.cancelLoad()
        #expect(c.state == .failed("Stopped before Docker had answered."))
        #expect(await waitOnMain(timeout: 20) { tool.has("ended") })
        #expect(tool.asked.count == 1)
    }

    /// A refresh works behind what is on screen, open rows included — also when
    /// it fails.
    @Test func aRefreshKeepsWhatIsOnScreen() async throws {
        let tool = try FakeTool("docker", Self.docker)
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        c.expandedGroups = ["app:1"]

        try tool.say("*) while [ ! -e go ]; do sleep 0.05; done; echo 'gone away' >&2; exit 1 ;;")
        c.refresh()
        #expect(c.state == .loading)
        #expect(c.images.count == 2)
        #expect(!c.canAct) // what a confirmation would name may be gone
        tool.touch("go")
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.images.count == 2)
        #expect(c.expandedGroups == ["app:1"])
        #expect(c.problems == ["Could not refresh — docker failed (exit 1): gone away. These are the previous figures."])
    }

    /// A confirmed prune goes on when the user leaves, is still announced when
    /// they come back, bars a second one, and says how it ended — once the rows it
    /// removed are off the screen.
    @Test func anActionOutlivesTheScreen() async throws {
        let prune = "\"image prune -a -f\") while [ ! -e go ]; do sleep 0.05; done; : > pruned ;;\n"
        let tool = try FakeTool("docker", prune + Self.docker)
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        c.pruneImages()
        #expect(c.runningAction == "Reclaim unused images")
        #expect(!c.canRefresh)
        #expect(await waitOnMain(timeout: 20) { tool.asked.contains("image prune -a -f") })

        c.stop()
        #expect(c.runningAction == "Reclaim unused images")
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.runningAction == "Reclaim unused images")
        c.pruneVolumes()
        #expect(!tool.asked.contains { $0.hasPrefix("volume prune") })

        try tool.say(prune + Self.pruned)
        tool.touch("go")
        #expect(await waitOnMain(timeout: 20) { c.runningAction == nil })
        #expect(c.images.map(\.name) == ["app:1"])
        #expect(c.lastOutcome == "Reclaim unused images: \(Format.bytes(1_000_000_000)) freed inside Docker")
        #expect(c.actionError == nil)
    }

    /// Failed while the user was elsewhere: told on the way back, by name.
    @Test func aFailureWaitsForTheUserToComeBack() async throws {
        let tool = try FakeTool("docker", "\"volume prune\"*) while [ ! -e go ]; do sleep 0.05; done; echo 'locked' >&2; exit 1 ;;\n"
                                + Self.docker)
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        c.pruneVolumes()
        c.stop()
        tool.touch("go")
        #expect(await waitOnMain(timeout: 20) { c.runningAction == nil })
        c.load(engine: engine(tool))
        #expect(c.actionError == "Docker — Reclaim unused volumes failed: locked")
    }

    @Test func aRunningActionCanBeStopped() async throws {
        let tool = try FakeTool("docker", "\"image prune\"*) : > started; exec sleep 60 ;;\n" + Self.docker)
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        c.pruneImages()
        #expect(await waitOnMain(timeout: 20) { tool.has("started") })
        c.stopAction()
        #expect(await waitOnMain(timeout: 20) { c.runningAction == nil })
        #expect(c.lastOutcome == "Reclaim unused images: stopped — what was already removed stays removed")
        #expect(c.actionError == nil)
        #expect(c.state == .ready)
    }

    /// Layers that could not be read say so, and are asked for again — they used
    /// to read "loading…" for ever.
    @Test func layersThatFailCanBeRetried() async throws {
        let tool = try FakeTool("docker", "history*) echo 'no such image' >&2; exit 1 ;;\n" + Self.docker)
        defer { tool.remove() }
        let c = ContainerController()
        c.load(engine: engine(tool))
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        let image = try #require(c.images.first)
        c.toggle(image)
        #expect(c.layers(for: image) == .loading)
        #expect(await waitOnMain(timeout: 20) { c.layers(for: image) != .loading })
        #expect(c.layers(for: image) == .failed("docker failed (exit 1): no such image"))

        try tool.say("history*) echo '{\"Size\":\"10\",\"CreatedBy\":\"RUN make\"}' ;;\n" + Self.docker)
        c.loadLayersIfNeeded(image)
        #expect(await waitOnMain(timeout: 20) { c.layers(for: image) != .loading })
        #expect(c.layers(for: image) == .loaded([CLayer(index: 0, size: 10, command: "RUN make")]))
        let calls = tool.asked.count
        c.loadLayersIfNeeded(image)
        #expect(tool.asked.count == calls)
    }

    @Test func aPruneNamesWhatItTakes() {
        #expect(ContainerController.listed([], total: 0) == "")
        #expect(ContainerController.listed(["a", "b"], total: 2) == "a\nb")
        let twelve = (1...12).map { "v\($0)" }
        #expect(ContainerController.listed(twelve, total: 12) == (1...10).map { "v\($0)" }.joined(separator: "\n") + "\nand 2 more")
        // The engine counts more than it named: the rest is not kept quiet.
        #expect(ContainerController.listed(["a"], total: 4) == "a\nand 3 more")
    }

    // MARK: Kubernetes

    private static let claims = """
    *"get pvc -A -o json") echo '{"items":[{"metadata":{"namespace":"db","name":"data"},"spec":{},"status":{"capacity":{"storage":"8Gi"},"phase":"Bound"}},{"metadata":{"namespace":"db","name":"logs"},"spec":{},"status":{"capacity":{"storage":"1Gi"},"phase":"Bound"}}]}' ;;
    """
    private static let rest = """
    *"get pods -A -o json") echo '{"items":[{"metadata":{"namespace":"db","name":"pg-0"},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"data"}}]}}]}' ;;
    *"get pv -o json") echo '{"items":[]}' ;;
    *"get nodes -o json") echo '{"items":[{"metadata":{"name":"n1"}},{"metadata":{"name":"n2"}}]}' ;;
    *nodes/n1/*) echo '{"pods":[{"volume":[{"usedBytes":1024,"pvcRef":{"namespace":"db","name":"data"}}]}]}' ;;
    *nodes/n2/*) echo 'Error from server (ServiceUnavailable): n2 is down' >&2; exit 1 ;;
    """

    @Test func aClusterThatRefusesSaysWhyAndCanBeAskedAgain() async throws {
        let tool = try FakeTool("kubectl", "*) echo 'error: context \"prod\" does not exist' >&2; exit 1 ;;")
        defer { tool.remove() }
        let c = KubernetesController(kubectl: { tool.path })
        c.load(context: "prod")
        #expect(await waitOnMain(timeout: 20) { c.state != .loading })
        #expect(c.state == .failed("kubectl failed (exit 1): error: context \"prod\" does not exist"))
        #expect(tool.asked.count == 1)

        try tool.say(Self.claims + "\n" + Self.rest)
        c.refresh()
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.pvcs.map(\.name) == ["data", "logs"])
        #expect(c.podsListed)
        #expect(c.pvcs.first?.used == 1024)
        #expect(c.pvcs.last?.used == nil)
        #expect(c.problems == ["Live usage: 1 of 2 nodes did not report — "
                               + "kubectl failed (exit 1): Error from server (ServiceUnavailable): n2 is down"])
    }

    @Test func withoutKubectlTheScreenSaysSo() async {
        let c = KubernetesController(kubectl: { nil })
        c.load(context: "prod")
        #expect(await waitOnMain(timeout: 20) { c.state != .loading })
        #expect(c.state == .failed("kubectl was not found on this Mac"))
    }

    /// Refused pods are a line beside the claims; a cluster gone silent ends the
    /// load there, with what had arrived.
    @Test func whatTheClusterWillNotSayIsNamed() async throws {
        let tool = try FakeTool("kubectl", Self.claims + "\n*\"get pods -A -o json\") echo 'pods is forbidden' >&2; exit 1 ;;\n" + Self.rest)
        defer { tool.remove() }
        let c = KubernetesController(kubectl: { tool.path })
        c.load(context: "dev")
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(!c.podsListed)
        #expect(c.problems.first == "Pods: kubectl failed (exit 1): pods is forbidden")
        #expect(c.usageAvailable)

        let before = tool.asked.count
        try tool.say(Self.claims + "\n*) exec sleep 60 ;;")
        VMProbe.$longestWait.withValue(1) { c.load(context: "dev") }
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.pvcs.count == 2)
        #expect(c.problems == ["Pods: kubectl did not answer within 1 second"])
        #expect(tool.asked.count == before + 2) // the claims, the pods, and no more
    }

    /// Leaving ends `kubectl` with the load; the figures of a refresh stay until
    /// their node reports again, and go if none does.
    @Test func aClusterRefreshKeepsTheOutline() async throws {
        let tool = try FakeTool("kubectl", Self.claims + "\n" + Self.rest)
        defer { tool.remove() }
        let c = KubernetesController(kubectl: { tool.path })
        c.load(context: "dev")
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        c.expandedNamespaces = ["db"]
        c.selection = .pvc("db/data")

        try tool.say(Self.claims + "\n*\"get nodes -o json\") while [ ! -e go ]; do sleep 0.05; done; echo '{\"items\":[]}' ;;\n" + Self.rest)
        c.refresh()
        #expect(await waitOnMain(timeout: 20) { c.step == "Listing nodes…" })
        #expect(c.pvcs.first?.used == 1024)
        #expect(c.expandedNamespaces == ["db"])
        #expect(c.selection == .pvc("db/data"))
        tool.touch("go")
        #expect(await waitOnMain(timeout: 20) { c.state == .ready })
        #expect(c.pvcs.first?.used == nil)
        #expect(!c.usageAvailable)

        try tool.say("*) trap ': > ended; exit 1' TERM; : > waiting; while :; do sleep 0.1; done ;;")
        c.refresh()
        #expect(await waitOnMain(timeout: 20) { tool.has("waiting") })
        c.stop()
        #expect(await waitOnMain(timeout: 20) { tool.has("ended") })
        #expect(c.state == .idle)
    }

    // MARK: What is there to analyse

    @Test func aStoppedEngineIsLeftOutAndAHungOneIsNamed() async throws {
        let stopped = try FakeTool("docker", "*) echo 'Cannot connect to the Docker daemon' >&2; exit 1 ;;")
        let hung = try FakeTool("podman", "*) exec sleep 60 ;;")
        defer { stopped.remove(); hung.remove() }
        let quiet = await ContainerProbe.detect(podman: nil, docker: stopped.path)
        #expect(quiet.items.isEmpty && quiet.problems.isEmpty)
        let found = await VMProbe.$longestWait.withValue(1) {
            await ContainerProbe.detect(podman: hung.path, docker: stopped.path)
        }
        #expect(found.items.isEmpty)
        #expect(found.problems == ["podman did not answer within 1 second"])
    }

    @Test func noCurrentContextIsNotAProblem() async throws {
        let tool = try FakeTool("kubectl", """
        "config get-contexts -o name") printf 'dev\\nprod\\n' ;;
        *) echo 'error: current-context is not set' >&2; exit 1 ;;
        """)
        defer { tool.remove() }
        let found = await K8sProbe.contexts(kubectl: tool.path)
        #expect(found.items.map(\.name) == ["dev", "prod"])
        let current = found.items.filter(\.isCurrent)
        #expect(current.isEmpty)
        #expect(found.problems.isEmpty)
    }
}

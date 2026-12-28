import Testing
import Foundation
import Synchronization
@testable import SpaceMatters

/// The home screen lists what a dozen things outside the app say of themselves:
/// disks, some of them on a network, and tools that can hang. None may hold up
/// the window, nor each other, nor take away what is already on screen.
@MainActor
@Suite struct HomeScreenTests {

    /// Answers held back until the test lets them go, one gate per name.
    private final class Gates: Sendable {
        private let open = Mutex<Set<String>>([])
        func release(_ names: String...) { open.withLock { $0.formUnion(names) } }
        func shut(_ name: String) { open.withLock { _ = $0.remove(name) } }
        func isOpen(_ name: String) -> Bool { open.withLock { $0.contains(name) } }
        func wait(_ name: String) { while !isOpen(name) { usleep(2_000) } }
        func pass(_ name: String) async {
            while !isOpen(name) { try? await Task.sleep(for: .milliseconds(2)) }
        }
    }

    private nonisolated static func disk(_ path: String, _ total: Int64) -> Volume {
        Volume(url: URL(fileURLWithPath: path), name: (path as NSString).lastPathComponent, total: total,
               available: total / 2, isInternal: true, isRemovable: false, isRoot: false)
    }

    private static func probes(_ gates: Gates, disks: @escaping @Sendable () -> [Volume]) -> SourceList.Probes {
        SourceList.Probes(
            mountPoints: { disks().map(\.url) },
            volume: { url in
                gates.wait(url.path)
                return disks().first { $0.url == url }
            },
            machines: {
                await gates.pass("machines")
                return Found(problems: ["colima did not answer within 20 seconds"])
            },
            engines: {
                await gates.pass("engines")
                return Found(items: [ContainerEngine(kind: .podman, executable: "/usr/bin/podman")])
            },
            contexts: {
                await gates.pass("contexts")
                return Found(items: [K8sContext(name: "dev", isCurrent: true)])
            })
    }

    /// Each answers for itself, and is listed after what is already there.
    @Test func aToolThatHangsHoldsUpNothing() async {
        let gates = Gates()
        let list = SourceList(probes: Self.probes(gates) { [Self.disk("/a", 100)] }, patience: 60)
        list.refresh()
        #expect(list.searching == Set(SourceList.Kind.allCases))
        gates.release("contexts")
        #expect(await waitOnMain(timeout: 20) { list.contexts.map(\.name) == ["dev"] })
        gates.release("/a")
        #expect(await waitOnMain(timeout: 20) { !list.searching.contains(.volumes) })
        #expect(list.volumes.map(\.name) == ["a"])
        #expect(list.searching == [.machines, .engines])
        gates.release("engines")
        #expect(await waitOnMain(timeout: 20) { list.engines.count == 1 })
        #expect(list.found == [.contexts, .volumes, .engines]) // in the order they came
        gates.release("machines")
        #expect(await waitOnMain(timeout: 20) { !list.isSearching })
        #expect(list.problems == ["colima did not answer within 20 seconds"])
    }

    /// A share whose server is gone keeps its card and its last figures, and is
    /// named. It is not asked a second time while it owes the first answer.
    @Test func aSilentDiskKeepsItsCard() async {
        let gates = Gates()
        gates.release("/a", "/share")
        let asked = Mutex<[String]>([])
        var probes = Self.probes(gates) { [Self.disk("/share", 50), Self.disk("/a", 100)] }
        let answer = probes.volume
        probes.volume = { url in
            asked.withLock { $0.append(url.path) }
            return answer(url)
        }
        let list = SourceList(probes: probes, patience: 1)
        list.refreshVolumes()
        #expect(await waitOnMain(timeout: 20) { !list.isSearching })
        #expect(list.volumes.map(\.name) == ["a", "share"])
        #expect(list.problems.isEmpty)

        gates.shut("/share")
        for _ in 0..<2 {
            list.refreshVolumes()
            #expect(await waitOnMain(timeout: 20) { !list.isSearching })
            #expect(list.volumes.map(\.name) == ["a", "share"])
            #expect(list.problems == ["“share” is not answering — its figures are the last it gave"])
        }
        #expect(asked.withLock { $0.filter { $0 == "/share" }.count } == 2)
        #expect(asked.withLock { $0.filter { $0 == "/a" }.count } == 3)
        gates.release("/share")
    }

    /// A disk plugged in while the disks are being listed: it is not missed.
    @Test func aDiskPluggedInDuringTheSearchIsListed() async {
        let gates = Gates()
        let more = Mutex(false)
        let list = SourceList(probes: Self.probes(gates) {
            [Self.disk("/a", 100)] + (more.withLock { $0 } ? [Self.disk("/b", 50)] : [])
        }, patience: 60)
        list.refreshVolumes()
        more.withLock { $0 = true }
        list.refreshVolumes()
        gates.release("/a", "/b")
        #expect(await waitOnMain(timeout: 20) { !list.isSearching })
        #expect(list.volumes.map(\.name) == ["a", "b"])
    }

    /// Going back home shows what was found, not an empty page being filled again.
    @Test func whatWasFoundStaysWhileItIsAskedAgain() async {
        let gates = Gates()
        gates.release("/a", "machines", "engines", "contexts")
        let list = SourceList(probes: Self.probes(gates) { [Self.disk("/a", 100)] }, patience: 60)
        list.refresh()
        #expect(await waitOnMain(timeout: 20) { !list.isSearching })
        let order = list.found
        list.refresh()
        #expect(list.isSearching)
        #expect(list.engines.count == 1 && list.contexts.count == 1 && list.volumes.count == 1)
        #expect(await waitOnMain(timeout: 20) { !list.isSearching })
        #expect(list.found == order)
    }

    /// Quitting asks first while something is being deleted, by name and wherever
    /// the user has gone since — and ends it when told to go ahead.
    @Test func quittingKnowsWhatIsBeingDeleted() async throws {
        let app = AppModel()
        #expect(app.deletionUnderWay == nil)
        let tool = try FakeTool("docker", """
        "image prune"*) : > started; exec sleep 60 ;;
        "system df --format json") echo '{"Type":"Images","TotalCount":"0","Active":"0","Size":"0B","Reclaimable":"0B"}' ;;
        "system df -v --format json") echo '{"Images":[],"Containers":[],"Volumes":[]}' ;;
        """)
        defer { tool.remove() }
        app.analyzeContainers(ContainerEngine(kind: .docker, executable: tool.path))
        #expect(await waitOnMain(timeout: 20) { app.containers.state == .ready })
        #expect(app.canRefresh)
        app.containers.pruneImages()
        #expect(!app.canRefresh)
        #expect(await waitOnMain(timeout: 20) { tool.has("started") })
        app.showSplash()
        #expect(app.deletionUnderWay == "Docker is still working: Reclaim unused images.")

        await app.windUp(within: 20)
        #expect(app.deletionUnderWay == nil)
    }
}

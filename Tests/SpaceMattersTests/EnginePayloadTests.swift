import Testing
import Foundation
@testable import SpaceMatters

/// Docker and Podman answer the same commands with different shapes, and reading
/// one with the other's keys does not fail: it yields empty identifiers and
/// zeroes, and a "Reclaim" button that never appears. Each decoder is pinned
/// against what its engine prints — Docker's recorded from Docker 29, trimmed to
/// the fields that matter.
@Suite struct EnginePayloadTests {

    // MARK: Docker

    static let dockerUsage = #"""
    {"Images":[
     {"Containers":"2","CreatedAt":"2026-12-16 03:08:47 +0000 UTC","Digest":"","ID":"sha256:2534616661192dcd95b129fa6f6a2b776ec1b3f38e31ef758f20f5b986d4f222","Repository":"swift","SharedSize":"655.3MB","Size":"4.12GB","Tag":"6.0-noble","UniqueSize":"3.466GB"},
     {"Containers":"2","CreatedAt":"2026-12-16 03:08:47 +0000 UTC","Digest":"","ID":"sha256:2534616661192dcd95b129fa6f6a2b776ec1b3f38e31ef758f20f5b986d4f222","Repository":"swift","SharedSize":"655.3MB","Size":"4.12GB","Tag":"latest","UniqueSize":"3.466GB"},
     {"Containers":"0","CreatedAt":"2026-12-16 03:05:25 +0000 UTC","Digest":"","ID":"sha256:0c3cb5ee1d26aaaa","Repository":"<none>","SharedSize":"N/A","Size":"5.06GB","Tag":"<none>","UniqueSize":"N/A"}],
     "Containers":[
     {"ID":"7d745eded73e84e3579bdddb603fd4a0a808e3536b9619753c8c77c33d1a4d75","Image":"swift:6.0-noble","LocalVolumes":"1","Names":"db","Size":"3.15MB (virtual 3.15GB)","State":"running","Status":"Up 2 seconds"}],
     "Volumes":[
     {"Driver":"local","Links":"1","Name":"used","Size":"5.243MB"},
     {"Driver":"local","Links":"0","Name":"free","Size":"0B"},
     {"Driver":"nfs","Links":"N/A","Name":"unknown","Size":"N/A"}],
     "BuildCache":null}
    """#

    @Test func dockerUsageIsReadWithDockerKeys() throws {
        let usage = ContainerQueries.parseDockerUsage(Self.dockerUsage)

        // Two tags on one image are one image on disk: two rows would count it
        // twice and share an identity in the list.
        #expect(usage.images.count == 2)
        let image = try #require(usage.images.first)
        // An empty id is what turned "Remove image" into `docker rmi ""`.
        #expect(image.shortID == "253461666119")
        #expect(image.name == "swift:6.0-noble")
        #expect(image.origin == .tagged)
        #expect(image.size == 4_120_000_000)
        #expect(image.uniqueSize == 3_466_000_000)
        #expect(image.inUse)
        #expect(image.created == Date(timeIntervalSince1970: 1_797_390_527))
        // "Not given" must not read as "removing it frees nothing".
        #expect(usage.images[1].uniqueSize == nil)
        #expect(usage.images[1].origin == .anonymous)
        #expect(!usage.images[1].inUse)

        let container = try #require(usage.containers.first)
        #expect(container.name == "db")
        #expect(container.shortID == "7d745eded73e")
        #expect(container.running)
        // What removing it frees, not its image all over again.
        #expect(container.size == 3_150_000)

        #expect(usage.volumes.map(\.name) == ["used", "free", "unknown"])
        #expect(usage.volumes.map(\.size) == [5_243_000, 0, 0])
        #expect(usage.volumes.map(\.inUse) == [true, false, true])
    }

    @Test func dockerSummaryFeedsTheReclaimButtons() throws {
        let rows = ContainerQueries.dfRows(try #require(ContainerQueries.parseJSONArray(#"""
        {"Active":"1","Reclaimable":"4.403GB (51%)","Size":"8.524GB","TotalCount":"2","Type":"Images"}
        {"Active":"2","Reclaimable":"0B (0%)","Size":"3.453MB","TotalCount":"2","Type":"Containers"}
        {"Active":"0","Reclaimable":"0B","Size":"0B","TotalCount":"0","Type":"Build Cache"}
        """#)))
        #expect(rows.map(\.size) == [8_524_000_000, 3_453_000, 0])
        #expect(rows.map(\.reclaimable) == [4_403_000_000, 0, 0])
        #expect(rows.map(\.total) == [2, 2, 0])
        #expect(rows.map(\.active) == [1, 2, 0])
    }

    @Test func garbageYieldsAnEmptySnapshot() {
        let usage = ContainerQueries.parseDockerUsage("Cannot connect to the Docker daemon")
        #expect(usage.images.isEmpty && usage.containers.isEmpty && usage.volumes.isEmpty)
    }

    // MARK: Podman

    @Test func podmanSummaryKeepsItsRawCounts() throws {
        let rows = ContainerQueries.dfRows(try #require(ContainerQueries.parseJSONArray(#"""
        [{"Type":"Images","Total":3,"Active":1,"RawSize":17300000001,"RawReclaimable":4200000001,"TotalCount":3,"Size":"17.3GB","Reclaimable":"4.2GB (24%)"}]
        """#)))
        #expect(rows.first?.size == 17_300_000_001)
        #expect(rows.first?.reclaimable == 4_200_000_001)
    }

    @Test func podmanContainerSizeIsItsOwnLayer() throws {
        let rows = try #require(ContainerQueries.parseJSONArray(#"""
        [{"Id":"abc123456789def0","Names":["db"],"Image":"docker.io/library/postgres:17","State":"running","Status":"Up 2 days","Size":{"rootFsSize":293800000,"rwSize":1500000}},
         {"Id":"def123456789abc0","Names":["old"],"Image":"docker.io/library/postgres:16","State":"exited","Status":"Exited (0)","Size":null}]
        """#))
        let containers = ContainerQueries.podmanContainers(rows)
        #expect(containers.map(\.size) == [1_500_000, 0])
        #expect(containers.map(\.name) == ["db", "old"])
        #expect(containers.map(\.running) == [true, false])
    }

    @Test func podmanVolumesTakeTheirSizeFromTheUsageTable() throws {
        let usage = ContainerQueries.parseVolumeUsage("""
        Images space usage:

        REPOSITORY                  TAG         IMAGE ID      CREATED     SIZE      SHARED SIZE  UNIQUE SIZE  CONTAINERS
        docker.io/library/postgres  17-alpine   5db836939fe3  2 months    293.8MB   8.94MB       284.9MB      1

        Containers space usage:

        CONTAINER ID  IMAGE         COMMAND     LOCAL VOLUMES  SIZE      CREATED     STATUS      NAMES
        abc123456789  postgres:17   postgres    1              1.5MB     2 days      running     db

        Local Volumes space usage:

        VOLUME NAME  LINKS       SIZE
        pgdata       1           48.21MB
        scratch      0           2.5GB
        """)
        let rows = try #require(ContainerQueries.parseJSONArray(
            #"[{"Name":"pgdata","Driver":"local"},{"Name":"scratch","Driver":"local"},{"Name":"late","Driver":"local"}]"#))
        let volumes = ContainerQueries.podmanVolumes(rows, usage: usage)

        #expect(volumes.map(\.size) == [48_210_000, 2_500_000_000, 0])
        // One the table does not know is not declared unused.
        #expect(volumes.map(\.inUse) == [true, false, true])
    }

    // MARK: Kubernetes

    @Test(arguments: [
        ("8Gi", 8_589_934_592), ("500M", 500_000_000), ("1Ei", 1_152_921_504_606_846_976),
        ("2E", 2_000_000_000_000_000_000), ("8589934592000m", 8_589_934_592), ("1024", 1024),
        // Out of range is the largest size there is, never a trap.
        ("64Ei", Int64.max), ("nan", 0), ("lots", 0), ("", 0),
    ] as [(String, Int64)])
    func quantitiesCoverEverySuffix(text: String, bytes: Int64) {
        #expect(K8sQueries.parseQuantity(text) == bytes)
    }
}

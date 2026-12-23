import Testing
import Foundation
@testable import SpaceMatters

/// What a multi-row ⌘⌫ really deletes, and when it asks first.
@Suite struct BulkDeletionTests {

    private func target(_ path: String, bytes: Int64 = 1, isDirectory: Bool = true) -> ScanController.DeletionTarget {
        ScanController.DeletionTarget(path: path, name: String(path.split(separator: "/").last ?? "/"),
                                      isDirectory: isDirectory, bytes: bytes)
    }

    private func paths(_ targets: [ScanController.DeletionTarget]) -> [String] {
        BulkDeletion.topLevel(targets).map(\.path)
    }

    // ⌘A over an opened folder selects the folder and its rows: the content
    // leaves with the folder, whatever the order and however deep.
    @Test func contentOfASelectedFolderIsDropped() {
        #expect(paths([target("/u/build"), target("/u/build/a/b.o", isDirectory: false), target("/u/docs")])
                == ["/u/build", "/u/docs"])
        #expect(paths([target("/u/build/a"), target("/u/build")]) == ["/u/build"])
    }

    // A shared prefix is not a parent.
    @Test func siblingsWithASharedPrefixStay() {
        #expect(paths([target("/u/build"), target("/u/build-old"), target("/u/builds/x")])
                == ["/u/build", "/u/build-old", "/u/builds/x"])
    }

    @Test func duplicatesCollapseAndFilesHaveNoContent() {
        #expect(paths([target("/u/a"), target("/u/a")]) == ["/u/a"])
        #expect(paths([target("/u/a", isDirectory: false), target("/u/a/b")]) == ["/u/a", "/u/a/b"])
        #expect(paths([target("/"), target("/u")]) == ["/"])
        #expect(paths([]).isEmpty)
    }

    @Test func asksOnlyBeyondTheThresholds() {
        let ten = (0..<10).map { target("/u/\($0)") }
        #expect(!BulkDeletion.needsConfirmation(ten))
        #expect(BulkDeletion.needsConfirmation(ten + [target("/u/10")]))
        #expect(!BulkDeletion.needsConfirmation([target("/u/a", bytes: 1 << 30)]))
        #expect(BulkDeletion.needsConfirmation([target("/u/a", bytes: 1 << 30), target("/u/b", bytes: 1)]))
    }

    @Test func summaryNamesOneItemAndCountsSeveral() {
        #expect(BulkDeletion.summary([target("/u/build", bytes: 512)]) == "“build” (512 B)")
        #expect(BulkDeletion.summary([target("/u/a", bytes: 500), target("/u/b", bytes: 12)]) == "2 items (512 B)")
    }

    @Test func reportKeepsEachReasonAndCapsTheList() {
        #expect(BulkDeletion.report([]) == nil)
        #expect(BulkDeletion.report(["A."]) == "A.")
        #expect(BulkDeletion.report(["A.", "B.", "C.", "D.", "E."]) == "A.\nB.\nC.\n… and 2 more.")
        #expect(ScanController.RemovalOutcome.removed.problem == nil)
        #expect(ScanController.RemovalOutcome.refused("No.").problem == "No.")
        #expect(ScanController.RemovalOutcome.failed("Locked.").problem == "Locked.")
    }
}

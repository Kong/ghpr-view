import XCTest
@testable import PRDashboard

/// The shared UI state document on disk, and the controller that owns it.
final class SavedViewUIStateStoreTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-saved-view-ui-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func state(selected: String = "alpha") -> SavedViewUIState {
        var state = SavedViewUIState()
        state.select(selected, on: .menuBar)
        state.setFilter(SavedViewQuickFilter(text: "ci"), for: selected)
        state.setPinOrder(
            SavedViewPinOrder(pinned: [SavedViewRowRef(repository: "kong/kong", number: 4)]),
            for: selected
        )
        return state
    }

    // MARK: - Store

    func testAStoreWithNoFileReportsMissingRatherThanAnEmptyDocument() {
        let store = SavedViewUIStateStore(directory: directory)

        XCTAssertEqual(store.load(), .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testTheFileLivesBesideViewsJSONInTheGivenDirectory() {
        let store = SavedViewUIStateStore(directory: directory)

        XCTAssertEqual(store.fileURL.lastPathComponent, "saved-view-ui-state.json")
        XCTAssertEqual(store.fileURL.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
    }

    func testSavingThenLoadingReturnsTheSameDocument() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let original = state()

        try store.save(original)

        XCTAssertEqual(store.load(), .loaded(original))
    }

    func testAnUnreadableFileIsReportedAndIsNotOverwritten() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let garbage = Data("not json at all".utf8)
        try garbage.write(to: store.fileURL)

        guard case .unreadable = store.load() else {
            return XCTFail("expected an unreadable outcome, got \(store.load())")
        }
        XCTAssertThrowsError(try store.save(state())) { error in
            XCTAssertEqual(error as? SavedViewUIStateStoreError, .unreadableExistingFile)
        }
        // The file is untouched, so a newer build that understands it can still read it.
        XCTAssertEqual(try Data(contentsOf: store.fileURL), garbage)
    }

    func testAFileThatExistsButCannotBeReadIsUnreadableRatherThanMissing() throws {
        let original = state(selected: "alpha")
        try SavedViewUIStateStore(directory: directory).save(original)

        struct TransientReadFailure: Error {}
        // The file is there and it is readable by the OS; only this build's read fails. Writing would
        // succeed, which is exactly the case that must not become a deletion.
        let store = SavedViewUIStateStore(
            directory: directory,
            reader: { _ in throw TransientReadFailure() }
        )

        guard case .unreadable = store.load() else {
            return XCTFail("expected unreadable, got \(store.load())")
        }
        XCTAssertThrowsError(try store.save(state(selected: "beta"))) { error in
            XCTAssertEqual(error as? SavedViewUIStateStoreError, .unreadableExistingFile)
        }
        // A healthy reader still sees the original document.
        XCTAssertEqual(SavedViewUIStateStore(directory: directory).load(), .loaded(original))
    }

    func testOnlyAFileNotFoundErrorIsReadAsAbsenceRatherThanAnyReadFailure() throws {
        // The mapping itself, without depending on how the OS happens to report a missing file: a
        // real `Data(contentsOf:)` for absent paths is covered by the test below.
        let absent = SavedViewUIStateStore(
            directory: directory,
            reader: { _ in throw CocoaError(.fileReadNoSuchFile) }
        )
        XCTAssertEqual(absent.load(), .missing)

        let otherFailure = SavedViewUIStateStore(
            directory: directory,
            reader: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        )
        guard case .unreadable = otherFailure.load() else {
            return XCTFail("expected unreadable, got \(otherFailure.load())")
        }
    }

    func testAnAbsentFileIsMissingAndIsWrittenNormally() throws {
        let store = SavedViewUIStateStore(directory: directory)
        XCTAssertEqual(store.load(), .missing)

        try store.save(state(selected: "beta"))

        XCTAssertEqual(store.load(), .loaded(state(selected: "beta")))
    }

    func testAFileFromANewerBuildIsReadOnly() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let future = Data("""
        {"version":\(SavedViewUIState.currentVersion + 1),"selectedBySurface":{"menuBar":"alpha"},"unknownField":true}
        """.utf8)
        try future.write(to: store.fileURL)

        XCTAssertEqual(store.load(), .newerVersion(SavedViewUIState.currentVersion + 1))
        XCTAssertThrowsError(try store.save(state())) { error in
            XCTAssertEqual(
                error as? SavedViewUIStateStoreError,
                .readOnlyNewerVersion(SavedViewUIState.currentVersion + 1)
            )
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), future)
    }

    func testAFailedWriteSurfacesToTheCallerAndLeavesThePreviousFile() throws {
        let store = SavedViewUIStateStore(directory: directory)
        try store.save(state(selected: "alpha"))

        struct DiskFull: Error {}
        let failing = SavedViewUIStateStore(directory: directory, writer: { _, _ in throw DiskFull() })

        XCTAssertThrowsError(try failing.save(state(selected: "beta")))
        XCTAssertEqual(store.load(), .loaded(state(selected: "alpha")))
    }

    func testTheWrittenFileIsReadableJSONWithTheCurrentVersion() throws {
        let store = SavedViewUIStateStore(directory: directory)
        try store.save(state())

        let data = try Data(contentsOf: store.fileURL)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(object?["version"] as? Int, SavedViewUIState.currentVersion)
        // Enum-keyed dictionaries are written as plain objects so the file stays diffable.
        let selection = object?["selectedBySurface"] as? [String: String]
        XCTAssertEqual(selection?["menuBar"], "alpha")
    }

    // MARK: - Controller

    @MainActor
    func testTheControllerLoadsWhatWasSavedAndReportsAFailedWrite() throws {
        let store = SavedViewUIStateStore(directory: directory)
        try store.save(state(selected: "alpha"))
        let controller = SavedViewUIStateController(store: store)

        controller.load()

        XCTAssertEqual(controller.state.selectedViewID(on: .menuBar), "alpha")
        XCTAssertNil(controller.persistError)
    }

    @MainActor
    func testAControllerOverAFailingStoreKeepsWorkingAndReportsTheError() {
        struct DiskFull: Error {}
        let store = SavedViewUIStateStore(directory: directory, writer: { _, _ in throw DiskFull() })
        let controller = SavedViewUIStateController(store: store)

        controller.select("beta", on: .menuBar)

        // The in-memory value still moves: the surface stays usable.
        XCTAssertEqual(controller.state.selectedViewID(on: .menuBar), "beta")
        XCTAssertNotNil(controller.persistError)
    }

    @MainActor
    func testTheMenuBarListIDIsOnlyAViewTheReaderChose() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        controller.viewsDidChange([
            SavedViewListItem(id: "alpha", order: 0, isPinned: false, isHidden: false),
            SavedViewListItem(id: "beta", order: 1, isPinned: true, isHidden: false)
        ])

        // The fixed All list owns the menu-bar fallback, so "nothing chosen" is not a view list.
        XCTAssertNil(controller.menuBarListViewID,
                     "No choice must read as All, not as the first visible view")

        controller.select("alpha", on: .menuBar)
        XCTAssertEqual(controller.menuBarListViewID, "alpha",
                       "A chosen view is the list the panel draws")

        controller.viewsDidChange([
            SavedViewListItem(id: "beta", order: 0, isPinned: true, isHidden: false)
        ])
        XCTAssertNil(controller.menuBarListViewID,
                     "A view that no longer exists must not keep the view list on screen")
    }

    @MainActor
    func testChangingTheCatalogBumpsTheRevisionAndPrunesDeletedViews() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        controller.viewsDidChange([
            SavedViewListItem(id: "alpha", order: 0, isPinned: false, isHidden: false),
            SavedViewListItem(id: "beta", order: 1, isPinned: true, isHidden: false),
        ])
        controller.setFilter(SavedViewQuickFilter(text: "keep"), for: "beta")
        let revision = controller.viewCatalogRevision

        // `beta` is deleted in a complete, already-saved catalog.
        controller.viewsDidChange([
            SavedViewListItem(id: "alpha", order: 0, isPinned: false, isHidden: false),
        ])

        XCTAssertEqual(controller.viewCatalogRevision, revision + 1)
        XCTAssertEqual(controller.filter(for: "beta"), SavedViewQuickFilter())
        XCTAssertEqual(controller.catalog.map(\.id), ["alpha"])
    }

    @MainActor
    func testHidingAViewKeepsItsFilterAndPinOrder() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        controller.viewsDidChange([SavedViewListItem(id: "beta", order: 0, isPinned: false, isHidden: false)])
        controller.setFilter(SavedViewQuickFilter(text: "keep"), for: "beta")
        controller.togglePin(SavedViewRowRef(repository: "kong/kong", number: 1), in: "beta")

        controller.viewsDidChange([SavedViewListItem(id: "beta", order: 0, isPinned: false, isHidden: true)])

        XCTAssertEqual(controller.filter(for: "beta").text, "keep")
        XCTAssertEqual(controller.pinOrder(for: "beta").count, 1)
    }

    @MainActor
    func testAScrollAnchorIsMemoryOnlyUntilItIsCommitted() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        let anchor = SavedViewRowRef(repository: "kong/kong", number: 9)

        controller.setScrollAnchor(anchor, for: "alpha")

        // Nothing is written yet: a scroll gesture must not become a stream of disk writes.
        XCTAssertEqual(store.load(), .missing)
        XCTAssertEqual(controller.scrollAnchor(for: "alpha"), anchor)

        controller.commitScrollAnchors()

        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertEqual(persisted.scrollAnchor(for: "alpha"), anchor)
    }

    @MainActor
    func testSelectionAndPinsAreWrittenImmediately() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()

        controller.select("alpha", on: .workspace)
        controller.togglePin(SavedViewRowRef(repository: "kong/kong", number: 1), in: "alpha")

        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertEqual(persisted.selectedViewID(on: .workspace), "alpha")
        XCTAssertEqual(persisted.pinOrder(for: "alpha").pinned.map(\.number), [1])
    }

    @MainActor
    func testTogglingTheSameRowTwiceLeavesNoPins() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        let ref = SavedViewRowRef(repository: "kong/kong", number: 1)

        controller.togglePin(ref, in: "alpha")
        controller.togglePin(ref, in: "alpha")

        XCTAssertTrue(controller.pinOrder(for: "alpha").isEmpty)
        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertTrue(persisted.pinOrderByView.isEmpty)
    }

    @MainActor
    func testTheControllerRendersWithTheFilterAndPinsItHolds() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        controller.setFilter(SavedViewQuickFilter(onlyBlocking: true), for: "alpha")
        let blocking = SavedViewAPIBlocker(kind: BlockerKind.ciFailed.rawValue, isBlocking: true, severity: 2, count: nil, since: nil)
        let view = SavedViewEvaluation(
            id: "alpha",
            name: "Alpha",
            kind: "builtin",
            scope: "personal",
            isPinned: false,
            isHidden: false,
            lastSyncedAt: nil,
            prs: [
                SavedViewEvaluationPR(
                    repository: "kong/kong",
                    number: 1,
                    title: "blocked",
                    authorLogin: nil,
                    url: URL(string: "https://github.com/kong/kong/pull/1")!,
                    stageRaw: PRStage.blocked.rawValue,
                    actorRaw: NextActor.author.rawValue,
                    blockers: [blocking],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    mergedAt: nil
                ),
                SavedViewEvaluationPR(
                    repository: "kong/kong",
                    number: 2,
                    title: "clean",
                    authorLogin: nil,
                    url: URL(string: "https://github.com/kong/kong/pull/2")!,
                    stageRaw: PRStage.ready.rawValue,
                    actorRaw: NextActor.me.rawValue,
                    blockers: [],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
                    mergedAt: nil
                ),
            ],
            membershipKnown: true,
            progress: nil,
            incompleteSources: []
        )

        let rendered = controller.rendered(view, load: .received)

        XCTAssertEqual(rendered.phase, .ready)
        XCTAssertEqual(rendered.allRows.map(\.ref.number), [1])
        XCTAssertEqual(rendered.filter.onlyBlocking, true)
    }
}

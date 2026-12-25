import XCTest
@testable import PRDashboard

/// The shared UI state document on disk, and the controller that owns it.
final class SavedViewUIStateStoreTests: XCTestCase {

    private let profile = SavedViewUIState.defaultProfileID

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
        state.select(selected, on: .menuBar, for: profile)
        state.setFilter(SavedViewQuickFilter(text: "ci"), for: selected, in: profile)
        state.setPinOrder(
            SavedViewPinOrder(pinned: [SavedViewRowRef(repository: "sampleorg/sampleorg", number: 4)]),
            for: selected,
            in: profile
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
        // Enum-keyed dictionaries are written as plain objects so the file stays diffable, and the
        // profile dimension is one more plain level rather than a second document.
        let byProfile = object?["selectionByProfile"] as? [String: [String: String]]
        XCTAssertEqual(byProfile?[profile]?["menuBar"], "alpha")
    }

    // MARK: - Controller

    @MainActor
    func testTheControllerLoadsWhatWasSavedAndReportsAFailedWrite() throws {
        let store = SavedViewUIStateStore(directory: directory)
        try store.save(state(selected: "alpha"))
        let controller = SavedViewUIStateController(store: store)

        controller.load()

        XCTAssertEqual(controller.state.selectedViewID(for: profile, on: .menuBar), "alpha")
        XCTAssertNil(controller.persistError)
    }

    @MainActor
    func testAControllerOverAFailingStoreKeepsWorkingAndReportsTheError() {
        struct DiskFull: Error {}
        let store = SavedViewUIStateStore(directory: directory, writer: { _, _ in throw DiskFull() })
        let controller = SavedViewUIStateController(store: store)

        controller.select("beta", on: .menuBar)

        // The in-memory value still moves: the surface stays usable.
        XCTAssertEqual(controller.state.selectedViewID(for: profile, on: .menuBar), "beta")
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
        controller.togglePin(SavedViewRowRef(repository: "sampleorg/sampleorg", number: 1), in: "beta")

        controller.viewsDidChange([SavedViewListItem(id: "beta", order: 0, isPinned: false, isHidden: true)])

        XCTAssertEqual(controller.filter(for: "beta").text, "keep")
        XCTAssertEqual(controller.pinOrder(for: "beta").count, 1)
    }

    @MainActor
    func testAScrollAnchorIsMemoryOnlyUntilItIsCommitted() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        let anchor = SavedViewRowRef(repository: "sampleorg/sampleorg", number: 9)

        controller.setScrollAnchor(anchor, for: "alpha")

        // Nothing is written yet: a scroll gesture must not become a stream of disk writes.
        XCTAssertEqual(store.load(), .missing)
        XCTAssertEqual(controller.scrollAnchor(for: "alpha"), anchor)

        controller.commitScrollAnchors()

        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertEqual(persisted.scrollAnchor(for: "alpha", in: profile), anchor)
    }

    @MainActor
    func testSelectionAndPinsAreWrittenImmediately() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()

        controller.select("alpha", on: .workspace)
        controller.togglePin(SavedViewRowRef(repository: "sampleorg/sampleorg", number: 1), in: "alpha")

        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertEqual(persisted.selectedViewID(for: profile, on: .workspace), "alpha")
        XCTAssertEqual(persisted.pinOrder(for: "alpha", in: profile).pinned.map(\.number), [1])
    }

    @MainActor
    func testTogglingTheSameRowTwiceLeavesNoPins() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store)
        controller.load()
        let ref = SavedViewRowRef(repository: "sampleorg/sampleorg", number: 1)

        controller.togglePin(ref, in: "alpha")
        controller.togglePin(ref, in: "alpha")

        XCTAssertTrue(controller.pinOrder(for: "alpha").isEmpty)
        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertTrue(persisted.pinOrderByProfile.isEmpty)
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
                    repository: "sampleorg/sampleorg",
                    number: 1,
                    title: "blocked",
                    authorLogin: nil,
                    url: URL(string: "https://github.com/sampleorg/sampleorg/pull/1")!,
                    stageRaw: PRStage.blocked.rawValue,
                    actorRaw: NextActor.author.rawValue,
                    blockers: [blocking],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    mergedAt: nil
                ),
                SavedViewEvaluationPR(
                    repository: "sampleorg/sampleorg",
                    number: 2,
                    title: "clean",
                    authorLogin: nil,
                    url: URL(string: "https://github.com/sampleorg/sampleorg/pull/2")!,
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

    // MARK: - §2.6: per-profile scope on disk

    /// A v1 file on disk is read as v2 with its four global keys under `personal-default`, and the
    /// next save writes the v2 shape — this is the migration the first `profiles.json` write triggers.
    func testAVersion1FileIsReadUnderTheDefaultProfileAndSavedAsVersion2() throws {
        let store = SavedViewUIStateStore(directory: directory)
        struct LegacyV1: Encodable {
            let version = 1
            let selectedBySurface = ["menuBar": "alpha"]
            let filterByView = ["alpha": SavedViewQuickFilter(text: "ci")]
        }
        try JSONEncoder().encode(LegacyV1()).write(to: store.fileURL)

        guard case .loaded(let loaded) = store.load() else {
            return XCTFail("a v1 file must load")
        }
        XCTAssertEqual(loaded.version, SavedViewUIState.currentVersion)
        XCTAssertEqual(loaded.selectedViewID(for: profile, on: .menuBar), "alpha")
        XCTAssertEqual(loaded.filter(for: "alpha", in: profile).text, "ci")

        // The rewrite itself, not its two halves: the operation the first profiles.json write runs.
        XCTAssertTrue(store.migrateToCurrentShape())

        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        XCTAssertEqual(written?["version"] as? Int, 2)
        XCTAssertNotNil(written?["selectionByProfile"])
        XCTAssertNil(written?["selectedBySurface"], "the v1 keys are not written again")
        // Migration is idempotent byte for byte: a second save of the same document changes nothing.
        let firstBytes = try Data(contentsOf: store.fileURL)
        XCTAssertTrue(store.migrateToCurrentShape(), "a second run still succeeds…")
        XCTAssertEqual(try Data(contentsOf: store.fileURL), firstBytes, "…and changes nothing")
    }

    /// A file a newer build owns is never rewritten by the migration, byte for byte.
    func testTheMigrationLeavesANewerBuildsFileAlone() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let newer = Data("{\"version\":3,\"selectionByProfile\":{}}".utf8)
        try newer.write(to: store.fileURL)

        XCTAssertFalse(store.migrateToCurrentShape())
        XCTAssertEqual(try Data(contentsOf: store.fileURL), newer)
    }

    /// The A/B round trip: each profile's state is read and written through its own scope, and
    /// switching back does not resurrect the other profile's filter.
    @MainActor
    func testSwitchingScopeIsolatesAProfilesStateFromAnothers() throws {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store, profileID: "team-a")
        controller.load()
        controller.setFilter(SavedViewQuickFilter(text: "a"), for: "alpha")
        controller.select("alpha", on: .menuBar)

        controller.setProfileScope("team-b")
        XCTAssertEqual(controller.filter(for: "alpha"), SavedViewQuickFilter(), "B must not inherit A's filter")
        XCTAssertNil(controller.selection(on: .menuBar).storedViewID)
        controller.setFilter(SavedViewQuickFilter(text: "b"), for: "beta")

        // The write while B is active must have kept A's state in the file.
        guard case .loaded(let persisted) = store.load() else {
            return XCTFail("expected a written document")
        }
        XCTAssertEqual(persisted.filter(for: "alpha", in: "team-a").text, "a")
        XCTAssertEqual(persisted.filter(for: "beta", in: "team-b").text, "b")

        controller.setProfileScope("team-a")
        XCTAssertEqual(controller.filter(for: "alpha").text, "a", "switching back restores A, not B")
        XCTAssertEqual(controller.selection(on: .menuBar).storedViewID, "alpha")
        XCTAssertEqual(controller.filter(for: "beta"), SavedViewQuickFilter())
    }
}

import XCTest
@testable import PRDashboard

/// The views catalog now lives in each profile's `views[]` inside `profiles.json` (§2.6). These
/// tests pin the two things that are only visible once the catalog is shared with the profile
/// document: which profile a read answers, and that a write touches exactly one profile under a
/// compare-and-swap instead of replaying a whole document over someone else's edit.
final class ProfileViewsStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profile-views-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func profileStore() -> ProfileStore { ProfileStore(directory: directory, clock: { self.now }) }

    private var viewsURL: URL { directory.appendingPathComponent(SavedViewsStore.fileName) }

    private func search(id: String) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id,
            name: id,
            kind: .search,
            source: SavedViewSource(query: "org:Kong is:pr is:open")
        )
    }

    private func views(_ store: ProfileStore, _ id: String) -> [SavedViewDefinition] {
        ProfileViewsStore(store: store, profileID: { id }).load().document.views
    }

    /// Two profiles, A and B, each with a distinct view, so "which profile answered" is unambiguous.
    private func seedTwoProfiles() throws {
        let store = profileStore()
        var document = ProfilesDocument(profiles: [
            Profile(id: "profile-a", name: "A", kind: .personal),
            Profile(id: "profile-b", name: "B", kind: .personal),
        ])
        document.profiles[0].views = [search(id: "view-a")]
        document.profiles[1].views = [search(id: "view-b")]
        document.activeProfileID = "profile-a"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
    }

    // MARK: - Four-state / read side (§4.6 spirit: which profile answers)

    func testEachProfileReadsItsOwnViews() throws {
        try seedTwoProfiles()
        let store = profileStore()
        XCTAssertEqual(views(store, "profile-a").map(\.id), ["view-a"])
        XCTAssertEqual(views(store, "profile-b").map(\.id), ["view-b"])
    }

    // MARK: - Write side: one profile only, under CAS

    func testEditWritesOnlyTheTargetProfile() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let b = ProfileViewsStore(store: store, profileID: { "profile-b" })
        let revision = b.snapshot().revision

        try b.applyViews([search(id: "view-b2")], expectedRevision: revision)

        XCTAssertEqual(views(store, "profile-a").map(\.id), ["view-a"], "A must be untouched by an edit to B")
        XCTAssertTrue(views(store, "profile-b").contains { $0.id == "view-b2" })
        XCTAssertFalse(views(store, "profile-a").contains { $0.id == "view-b2" })
    }

    func testStaleRevisionIsRejectedAndTheDocumentIsUnchanged() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let b = ProfileViewsStore(store: store, profileID: { "profile-b" })
        // Force a different revision by writing A through the store, then try B at the old one.
        let stale = b.snapshot().revision
        let a = ProfileViewsStore(store: store, profileID: { "profile-a" })
        try a.applyViews([search(id: "view-a2")], expectedRevision: stale)

        XCTAssertThrowsError(try b.applyViews([search(id: "view-b2")], expectedRevision: stale)) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .previewIsStale)
        }
        XCTAssertTrue(views(store, "profile-b").contains { $0.id == "view-b" }, "rejected write must leave B as it was")
        XCTAssertFalse(views(store, "profile-b").contains { $0.id == "view-b2" })
    }

    /// The lost-update shape: A and B both read the same revision, A writes, then B writes at its
    /// now-stale revision. A `load()+save()` implementation would let B's write land and revert A;
    /// a closed CAS rejects B and leaves A standing.
    func testConcurrentEditToAnotherProfileIsRejectedNotLost() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let a = ProfileViewsStore(store: store, profileID: { "profile-a" })
        let b = ProfileViewsStore(store: store, profileID: { "profile-b" })
        let shared = a.snapshot().revision
        XCTAssertEqual(shared, b.snapshot().revision, "both read the same committed revision")

        try a.applyViews([search(id: "view-a2")], expectedRevision: shared)

        XCTAssertThrowsError(try b.applyViews([search(id: "view-b2")], expectedRevision: shared)) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .previewIsStale)
        }
        // A's write survives; B's rejected write did not revert it and did not land.
        XCTAssertTrue(views(store, "profile-a").contains { $0.id == "view-a2" })
        XCTAssertFalse(views(store, "profile-b").contains { $0.id == "view-b2" })
    }

    // MARK: - §2.6: after migration views.json is read-only history

    func testWritingAProfileDoesNotTouchViewsJSONBytes() throws {
        // Seed a legacy views.json, then let ProfileStore migrate; the bytes must stay put.
        try SavedViewsCodec.encode(SavedViewsDocument(views: [search(id: "legacy")]))
            .write(to: viewsURL)
        let before = try Data(contentsOf: viewsURL)

        let store = profileStore()
        var document = store.snapshot().document
        if let index = document.profiles.firstIndex(where: { $0.id == document.activeProfileID }) {
            document.profiles[index].views = [search(id: "written")]
            _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        }

        let after = try Data(contentsOf: viewsURL)
        XCTAssertEqual(before, after, "views.json is retired: writing a profile must not rewrite it")
    }
}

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
            source: SavedViewSource(query: "org:SampleOrg is:pr is:open")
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

    // MARK: - A document that could not be read is a problem, not an empty catalog

    /// Codex review on PR #38: this adapter used to answer `problem: nil` over whatever
    /// `ProfileStore` reported. A damaged `profiles.json` then reached the caller as a successful
    /// empty catalog — authoritative, because the bytes are still revisioned — which prunes the
    /// active profile's filters, pins and scroll anchors. Restoring the file does not restore those.
    func testAnUnreadableDocumentIsReportedRatherThanAnsweredAsAnEmptyCatalog() throws {
        try Data("not json".utf8).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))

        let snapshot = ProfileViewsStore(store: profileStore(), profileID: { nil }).snapshot()

        XCTAssertEqual(snapshot.load.problem, .unreadable(backupURL: nil))
        XCTAssertFalse(snapshot.load.diagnostics.isEmpty, "the reason travels with the problem")
        XCTAssertNotEqual(snapshot.revision, 0, "the bytes that failed to decode are still what a write compares")
        XCTAssertTrue(snapshot.load.document.views.isEmpty)
    }

    /// A newer schema decodes as far as this build understands it and stays read-only through this
    /// seam too: Settings must not offer a write the store would refuse anyway.
    func testANewerSchemaStaysReadOnlyThroughTheViewsSeam() throws {
        var document = ProfilesDocument(profiles: [Profile(id: "p", name: "P", kind: .personal)])
        document.schemaVersion = ProfilesDocument.currentVersion + 1
        document.profiles[0].views = [search(id: "view-p")]
        try ProfilesCodec.encode(document).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))

        let load = ProfileViewsStore(store: profileStore(), profileID: { "p" }).load()

        XCTAssertEqual(load.problem, .unsupportedVersion(found: ProfilesDocument.currentVersion + 1))
        XCTAssertTrue(load.isReadOnly)
        XCTAssertEqual(load.document.views.map(\.id), ["view-p"], "what this build understands is still shown")
    }

    /// The opposite mistake: `ProfileStore` also reports benign repairs (an over-pinned profile is
    /// trimmed in memory). Those are not an incomplete read, and carrying them through would turn
    /// off pruning for good, because the caller treats any diagnostic as "cannot tell what was
    /// deleted".
    func testABenignRepairDoesNotLookLikeAnIncompleteRead() throws {
        var pinned: [SavedViewDefinition] = []
        for index in 1...(Profile.maxPinnedViews + 1) {
            var view = search(id: "pinned-\(index)")
            view.display.pinned = true
            pinned.append(view)
        }
        var document = ProfilesDocument(profiles: [Profile(id: "p", name: "P", kind: .personal)])
        document.profiles[0].views = pinned
        try ProfilesCodec.encode(document).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))

        let snapshot = ProfileViewsStore(store: profileStore(), profileID: { "p" }).snapshot()

        XCTAssertNil(snapshot.load.problem)
        XCTAssertTrue(snapshot.load.diagnostics.isEmpty, "a repair is not a read failure")
        XCTAssertEqual(snapshot.load.document.views.count, pinned.count, "the file's views are all still there")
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

    /// The pin only holds if a write answers the named profile exactly. If that profile has been
    /// deleted since the draft was opened, the write is refused — never redirected into whichever
    /// profile is active now, which would silently overwrite another profile's views.
    func testWritingToADeletedProfileIsRefusedAndNothingChanges() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let a = ProfileViewsStore(store: store, profileID: { "profile-a" })

        var document = store.snapshot().document
        document.profiles.removeAll { $0.id == "profile-a" }
        document.activeProfileID = "profile-b"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        let activeBefore = store.snapshot().document.activeProfileID
        let bBefore = views(store, "profile-b").map(\.id)
        let revision = store.snapshot().revision

        XCTAssertThrowsError(try a.applyViews([search(id: "view-a2")], expectedRevision: revision)) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .unknownView("profile-a"))
        }
        XCTAssertEqual(store.snapshot().document.activeProfileID, activeBefore, "active profile must not move")
        XCTAssertEqual(views(store, "profile-b").map(\.id), bBefore, "another profile's views must not be overwritten")
        XCTAssertFalse(views(store, "profile-b").contains { $0.id == "view-a2" })
    }

    // MARK: - Profile pill visibility (S1 / S2)

    @MainActor
    func testSwitcherIsHiddenWithASingleProfile() {
        let model = ProfilePillModel()
        model.refresh(from: profileStore()) // first launch derives one profile
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertFalse(model.showsSwitcher, "S1: one profile keeps the panel unchanged")
    }

    @MainActor
    func testSwitcherShowsBothProfilesAndMarksTheActiveOne() throws {
        try seedTwoProfiles()
        let model = ProfilePillModel()
        model.refresh(from: profileStore())
        XCTAssertTrue(model.showsSwitcher)
        XCTAssertEqual(model.profiles.map(\.id), ["profile-a", "profile-b"])
        XCTAssertEqual(model.activeProfileID, "profile-a")
    }

    @MainActor
    func testPillReflectsAProfileChangedOutsideTheButton() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let model = ProfilePillModel()
        model.refresh(from: store)
        let first = model.activeProfileID
        XCTAssertEqual(first, "profile-a")
        // A socket switch changes the file's active profile without going through the pill.
        _ = try store.use(profileID: "profile-b", expectedRevision: store.snapshot().revision)
        model.refresh(from: store)
        let after = model.activeProfileID
        XCTAssertEqual(after, "profile-b", "the pill follows the store, not its own button")
    }

    @MainActor
    func testPillFollowsTheAdoptedDocumentNotASecondRead() throws {
        try seedTwoProfiles()
        let store = profileStore()
        // Disk says B, but the document a caller already holds names A.
        _ = try store.use(profileID: "profile-b", expectedRevision: store.snapshot().revision)
        var document = store.snapshot().document
        document.activeProfileID = "profile-a"
        let model = ProfilePillModel()
        model.refresh(from: document)
        let shown = model.activeProfileID
        XCTAssertEqual(shown, "profile-a",
                       "the pill follows the adopted document, not a second read of the store")
    }

    // MARK: - (b) the editor says which profile it edits, and keeps saying it

    @MainActor
    func testEditingProfileLabelIsPinnedAndSurvivesASwitch() throws {
        try seedTwoProfiles()
        let store = profileStore()
        // The editor for profile A, pinned at open time, as defaultStore() does.
        let pinned = "profile-a"
        let model = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { pinned })
        )
        XCTAssertEqual(model.editingProfileTitle, "A")

        // Switch the active profile underneath the open editor.
        _ = try store.use(profileID: "profile-b", expectedRevision: store.snapshot().revision)

        // (b): the label still says A. That a save reaches A is proven separately, by
        // testEditWritesOnlyTheTargetProfile; this case is about the label only.
        XCTAssertEqual(model.editingProfileTitle, "A", "the label must not follow the active profile")
        XCTAssertEqual(views(store, "profile-a").map(\.id), ["view-a"])
        XCTAssertEqual(views(store, "profile-b").map(\.id), ["view-b"])
    }

    /// A profile deleted under an open editor is the one moment the label has to warn: Save will
    /// refuse with `unknownView`, and a plain name would read like an ordinary profile.
    func testEditingProfileLabelMarksADeletedProfileAsMissing() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let model = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { "profile-gone" })
        )
        XCTAssertEqual(model.editingProfileTitle, "profile-gone (missing)")

        // Delete A while an editor for A is open: the label says missing rather than "A".
        let pinnedA = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { "profile-a" })
        )
        XCTAssertEqual(pinnedA.editingProfileTitle, "A")
        var document = store.snapshot().document
        document.profiles.removeAll { $0.id == "profile-a" }
        document.activeProfileID = "profile-b"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        XCTAssertEqual(pinnedA.editingProfileTitle, "profile-a (missing)")
    }

    // MARK: - (c) the preview is judged by the profile the editor writes to

    /// Codex review on PR #38: the editor pins the profile it was opened for, but the preview used
    /// to resolve the *active* profile's blocker rules. With different defaults and a draft that
    /// leaves them unset, a draft opened under A then judged under B previews membership and
    /// verdicts the Save (which still reaches A) will not produce.
    func testEditingProfileDefaultsFollowThePinnedProfileNotTheActiveOne() throws {
        try seedTwoProfiles()
        let store = profileStore()
        var document = store.snapshot().document
        document.profiles[0].defaultBlockerRules.staleHours = 71
        document.profiles[1].defaultBlockerRules.staleHours = 12
        document.activeProfileID = "profile-b"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        let pinnedA = ProfileViewsStore(store: store, profileID: { "profile-a" })
        XCTAssertEqual(
            pinnedA.editingProfileDefaults,
            .available(BlockerRules(staleHours: 71)),
            "the pinned profile's rules, not the active one's"
        )
        let pinnedB = ProfileViewsStore(store: store, profileID: { "profile-b" })
        XCTAssertEqual(pinnedB.editingProfileDefaults, .available(BlockerRules(staleHours: 12)))
        // A store that knows no profiles pins none, so the caller keeps its own fallback.
        XCTAssertEqual(SavedViewsStore(directory: directory).editingProfileDefaults, .noPin)
    }

    /// A profile deleted under an open editor must not lend the active profile's rules to the
    /// preview: the Save is refused at that point, so there is no outcome to describe.
    func testEditingProfileDefaultsOfADeletedProfileAreNotBorrowedFromTheActiveOne() throws {
        try seedTwoProfiles()
        let store = profileStore()
        var document = store.snapshot().document
        document.profiles[0].defaultBlockerRules.staleHours = 71
        document.profiles[1].defaultBlockerRules.staleHours = 12
        document.profiles.removeAll { $0.id == "profile-a" }
        document.activeProfileID = "profile-b"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        let pinnedA = ProfileViewsStore(store: store, profileID: { "profile-a" })
        XCTAssertEqual(
            pinnedA.editingProfileDefaults,
            .missing,
            "a missing target must be its own state, not the active profile's rules"
        )
    }

    /// The wiring itself: the editor hands its store's pinned defaults to the provider, so a
    /// preview taken after the active profile switched is still judged by the profile a Save
    /// reaches. The completeness gate is the provider's business and is not touched here.
    @MainActor
    func testPreviewIsJudgedByThePinnedProfilesDefaultsAfterASwitch() throws {
        try seedTwoProfiles()
        let store = profileStore()
        var document = store.snapshot().document
        document.profiles[0].defaultBlockerRules.staleHours = 71
        document.profiles[1].defaultBlockerRules.staleHours = 12
        document.activeProfileID = "profile-b"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        var seen: BlockerRules?
        let model = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { "profile-a" }),
            previewProvider: { _, rules, _ in
                seen = rules
                return nil
            }
        )
        XCTAssertEqual(model.editingProfileTitle, "A", "the editor is still pinned to A")

        model.beginEdit("view-a")
        model.requestPreview()

        XCTAssertEqual(
            seen?.staleHours,
            71,
            "the provider must receive A's defaults, not the now-active B's"
        )

        // The other half of the contract: a store with no profile to pin passes `nil`, and the
        // provider is then the one that falls back to the active profile — the only profile such a
        // store's Save could reach.
        var legacySeen: BlockerRules?
        var sawLegacyProvider = false
        let legacy = SettingsViewsModel(
            store: SavedViewsStore(directory: directory),
            previewProvider: { _, rules, _ in
                sawLegacyProvider = true
                legacySeen = rules
                return nil
            }
        )
        legacy.beginNewView(kind: .search)
        legacy.editor?.name = "Legacy"
        legacy.editor?.query = "is:pr"
        legacy.requestPreview()
        XCTAssertTrue(sawLegacyProvider, "the legacy editor still previews")
        XCTAssertNil(legacySeen, "no pin means no pinned rules; the provider supplies the fallback")
    }

    /// A deleted pinned profile is reported as *unavailable*, not previewed under the active
    /// profile's rules: the Save is refused, so a preview could only show verdicts that will never
    /// be saved. The provider must not even be asked — asserting only "preview is nil" would also
    /// pass for a provider that was called and returned nil, so the call count is the real check.
    @MainActor
    func testADeletedPinnedProfileMakesThePreviewUnavailableWithoutAsking() throws {
        try seedTwoProfiles()
        let store = profileStore()
        var document = store.snapshot().document
        document.profiles[0].defaultBlockerRules.staleHours = 71
        document.profiles[1].defaultBlockerRules.staleHours = 12
        document.activeProfileID = "profile-b"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        var providerCalls = 0
        var seen: BlockerRules?
        let model = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { "profile-a" }),
            previewProvider: { _, rules, _ in
                providerCalls += 1
                seen = rules
                return nil
            }
        )
        model.beginEdit("view-a")

        // Delete A while the editor for A is open.
        var deleted = store.snapshot().document
        deleted.profiles.removeAll { $0.id == "profile-a" }
        _ = try store.applyProfiles(deleted, expectedRevision: store.snapshot().revision)

        model.requestPreview()

        XCTAssertEqual(model.editingProfileTitle, "profile-a (missing)")
        XCTAssertEqual(providerCalls, 0, "a missing target must not be previewed under someone else's rules")
        XCTAssertNil(seen)
        XCTAssertNil(model.preview)
        XCTAssertTrue(model.previewTargetMissing, "the page says the target is gone")
        XCTAssertFalse(model.previewUnavailable, "this build can preview; the profile is what is missing")
    }

    /// The notice is about one draft's target, so it must not outlive that draft. Opening or
    /// cancelling the editor for another view would otherwise show "this view's profile is gone"
    /// about a profile that is perfectly present.
    @MainActor
    func testTheMissingTargetNoticeDoesNotFollowTheEditorToTheNextDraft() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let model = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { "profile-a" }),
            previewProvider: { _, _, _ in nil }
        )
        model.beginEdit("view-a")
        var deleted = store.snapshot().document
        deleted.profiles.removeAll { $0.id == "profile-a" }
        deleted.activeProfileID = "profile-b"
        _ = try store.applyProfiles(deleted, expectedRevision: store.snapshot().revision)
        model.requestPreview()
        XCTAssertTrue(model.previewTargetMissing, "precondition: the target is reported missing")

        // Opening a fresh draft straight from the missing state must clear the notice on its own:
        // no cancel in between, so this path exercises beginEditing's reset rather than cancelEditing's.
        model.beginNewView(kind: .search)
        XCTAssertFalse(
            model.previewTargetMissing,
            "opening another draft starts from a clean state, even when the last draft's target was missing"
        )

        // Re-enter the missing state from the new draft, then cancel it: cancelEditing must also drop it.
        model.editor?.name = "Another"
        model.editor?.query = "is:pr"
        model.requestPreview()
        XCTAssertTrue(model.previewTargetMissing, "precondition: the pinned profile is still missing")
        model.cancelEditing()
        XCTAssertFalse(
            model.previewTargetMissing,
            "cancelling the draft must drop its notice, or the next editor starts with a lie on screen"
        )
    }

    // MARK: - The switch action (ProfileSwitch)

    func testSwitchCommitsTheChoiceAndActivates() throws {
        try seedTwoProfiles()
        let store = profileStore()
        var activated = 0
        try ProfileSwitch.commit("profile-b", in: store) { activated += 1 }
        XCTAssertEqual(store.snapshot().document.activeProfileID, "profile-b")
        XCTAssertEqual(activated, 1)
    }

    func testSwitchingToTheActiveProfileActivatesButWritesNothing() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let revision = store.snapshot().revision
        var activated = 0
        try ProfileSwitch.commit("profile-a", in: store) { activated += 1 } // already active
        XCTAssertEqual(store.snapshot().revision, revision, "same-id switch writes nothing")
        XCTAssertEqual(store.snapshot().document.activeProfileID, "profile-a")
        XCTAssertEqual(activated, 1, "but the activation entry still runs, for retry")
    }

    func testSwitchToAMissingProfileThrowsWithoutActivating() throws {
        try seedTwoProfiles()
        let store = profileStore()
        let before = store.snapshot().document.activeProfileID
        var activated = 0
        XCTAssertThrowsError(try ProfileSwitch.commit("missing", in: store) { activated += 1 })
        XCTAssertEqual(activated, 0, "a refused switch must not arm")
        XCTAssertEqual(store.snapshot().document.activeProfileID, before)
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

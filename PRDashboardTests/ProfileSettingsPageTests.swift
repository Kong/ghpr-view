import XCTest
@testable import PRDashboard

/// Settings → Profiles owns no rules of its own: it maps form text onto `ProfileDraft`, hands it to
/// the same store entries the CLI uses, and keeps the person's typing when a save is refused.
@MainActor
final class ProfileSettingsPageTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profile-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func store() -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    /// A second `profiles.json` in its own directory, for "export here, import there" tests.
    private func otherStore() throws -> ProfileStore {
        let url = directory.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ProfileStore(directory: url, clock: { self.now })
    }

    private func model(_ store: ProfileStore? = nil, adopted: (() -> Void)? = nil) -> ProfileSettingsModel {
        let model = ProfileSettingsModel(store: store ?? self.store(), adoptCommittedProfiles: { _ in adopted?() })
        model.reload()
        return model
    }

    // MARK: - Creating

    func testABlankFormStartsAsAPersonalProfile() {
        let model = model()
        model.beginCreate()
        XCTAssertEqual(model.form, ProfileFormDraft())
        XCTAssertNil(model.editingID)
        XCTAssertTrue(model.profiles.map(\.id).contains(ProfilesDocument.defaultProfileID))
    }

    func testADuplicateNameIsReportedBeforeSavingAndBlocksTheButton() {
        let model = model()
        let existing = model.profiles[0]
        model.beginCreate()
        model.updateForm {
            $0.id = "team-one"
            $0.name = existing.name
        }
        XCTAssertTrue(model.violations.contains(.duplicateName(existing.name)))
        XCTAssertFalse(model.canSave)
    }

    func testCreatingAProfileWritesItAndKeepsTheActiveOne() throws {
        let store = store()
        var changed = 0
        let model = model(store, adopted: { changed += 1 })
        let activeBefore = store.snapshot().document.activeProfileID

        model.beginCreate()
        XCTAssertFalse(model.hasUnsavedWork, "opening a blank form does not count as a change")
        model.updateForm {
            $0.id = "team-ops"
            $0.name = "Team Ops"
            $0.kind = .team
            $0.members = "alice, bob"
            $0.accent = "green"
        }
        XCTAssertTrue(model.hasUnsavedWork)
        XCTAssertTrue(model.violations.isEmpty, "a valid team draft has nothing to report")
        model.saveForm()

        let document = store.snapshot().document
        XCTAssertEqual(document.profiles.map(\.id), ["personal-default", "team-ops"])
        XCTAssertEqual(document.activeProfileID, activeBefore, "creating must not switch profiles")
        XCTAssertEqual(document.profiles[1].teamContext?.members.map(\.login), ["alice", "bob"])
        XCTAssertEqual(document.profiles[1].accent, "green")
        XCTAssertEqual(changed, 1)
        XCTAssertNil(model.form, "a successful save closes the form")
        XCTAssertFalse(model.hasUnsavedWork)
        XCTAssertEqual(model.profiles.count, 2, "the page re-read the file")
    }

    func testATeamProfileNeedsAtLeastOneMember() {
        let model = model()
        model.beginCreate()
        model.updateForm {
            $0.id = "team-empty"
            $0.name = "Empty"
            $0.kind = .team
        }
        XCTAssertTrue(model.violations.contains(.manualRosterIsEmpty("team-empty")))
        XCTAssertFalse(model.canSave)
    }

    // MARK: - Editing

    func testEditingFillsTheFormFromTheProfile() {
        let model = model()
        let profile = model.profiles[0]
        model.beginEdit(profile.id)
        XCTAssertEqual(model.editingID, profile.id)
        XCTAssertEqual(model.form?.name, profile.name)
        XCTAssertEqual(model.form?.kind, profile.kind)
        XCTAssertEqual(model.form?.notificationMode, profile.notificationMode)
    }

    func testEditingWritesOnlyTheFieldsTheFormOwns() throws {
        let store = store()
        let model = model(store)
        let before = store.snapshot().document.profiles[0]

        model.beginEdit(before.id)
        model.updateForm {
            $0.name = "Renamed"
            $0.notificationMode = .focusMute
            $0.accent = "#FF8800"
            $0.kind = .team
        }
        model.saveForm()

        let after = try XCTUnwrap(store.snapshot().document.profile(id: before.id))
        XCTAssertEqual(after.name, "Renamed")
        XCTAssertEqual(after.notificationMode, .focusMute)
        XCTAssertEqual(after.accent, "#FF8800")
        XCTAssertEqual(after.kind, before.kind, "the kind is not the form's to change")
        XCTAssertEqual(after.views, before.views, "editing a name must not drop curated views")
        XCTAssertEqual(after.teamContext, before.teamContext)
    }

    func testAConflictKeepsTheDraftAndIsNotReplayed() throws {
        let mine = store()
        let theirs = store()
        let model = model(mine)

        model.beginCreate()
        XCTAssertFalse(model.hasUnsavedWork, "an untouched form is not dirty")
        model.updateForm {
            $0.id = "second"
            $0.name = "Second"
        }
        XCTAssertTrue(model.hasUnsavedWork, "Basic form edits participate in the dirty check")
        // Someone else writes first: the form's revision is now stale.
        var document = theirs.snapshot().document
        document.profiles.append(Profile(id: "outside", name: "Outside", kind: .personal))
        _ = try theirs.applyProfiles(document, expectedRevision: theirs.snapshot().revision)

        model.saveForm()
        XCTAssertNotNil(model.form, "a refused save keeps everything typed")
        XCTAssertTrue(model.hasUnsavedWork, "a refused save keeps the form dirty")
        XCTAssertEqual(model.form?.name, "Second")
        XCTAssertTrue(model.message?.contains("changed since") == true)
        XCTAssertFalse(mine.snapshot().document.profiles.contains { $0.id == "second" })

        // Without reopening the form the revision is still the old one: the same save is refused
        // again rather than replayed over the file the person has not seen.
        model.saveForm()
        XCTAssertNotNil(model.form)
        XCTAssertFalse(mine.snapshot().document.profiles.contains { $0.id == "second" })
        model.cancelForm()
        XCTAssertFalse(model.hasUnsavedWork)
    }

    // MARK: - Page lifecycle

    func testEnteringThePageReadsTheListAndLeavingDropsTheForm() {
        let store = store()
        let model = model(store)
        model.beginCreate()
        model.updateForm { $0.name = "Half typed" }
        XCTAssertNotNil(model.form)
        XCTAssertFalse(model.canSave, "a half-typed form is not saveable yet")

        model.leavePage()
        XCTAssertNil(model.form, "leaving the page drops the draft so it cannot block the window Save")
        XCTAssertNil(model.editingID)
    }

    func testReturningToThePageKeepsTheFormBeingFilled() {
        let model = model()
        model.beginCreate()
        model.updateForm {
            $0.id = "typed"
            $0.name = "Half typed"
        }
        let typed = model.form

        model.show()
        XCTAssertEqual(model.form, typed, "opening the current page again is not a reason to lose typing")
    }

    func testEnteringWithNoFormReadsAProfileAddedElsewhere() throws {
        let store = store()
        let model = model(store)
        // Another writer — the CLI or a second window — adds a profile while Settings is open.
        let snapshot = store.snapshot()
        _ = try store.createProfile(
            ProfileDraft(id: "from-cli", name: "From CLI", kind: .personal),
            expectedRevision: snapshot.revision
        )
        XCTAssertEqual(model.profiles.count, 1)

        model.show()
        XCTAssertEqual(model.profiles.map(\.id), ["personal-default", "from-cli"])
    }

    func testAnOpenFormRefusesToBeReplacedByAnotherProfile() {
        let model = model()
        model.beginCreate()
        model.updateForm {
            $0.id = "mine"
            $0.name = "Mine"
        }
        let typed = model.form

        model.beginCreate()
        model.beginEdit(ProfilesDocument.defaultProfileID)

        XCTAssertEqual(model.form, typed, "the open draft is not replaced from under the person")
        XCTAssertNil(model.editingID)
    }

    // MARK: - Import and export

    func testImportAddsANewProfileWithNotificationsOffAndKeepsTheActiveOne() throws {
        // The default profile cannot be imported over, so the package carries a second one.
        let source = store()
        let snapshot = source.snapshot()
        _ = try source.createProfile(
            ProfileDraft(id: "team-source", name: "Team Source", kind: .team, members: ["alice"]),
            expectedRevision: snapshot.revision
        )
        let data = try source.exportPackage(profileID: "team-source")

        let target = try otherStore()
        var adopted = 0
        let model = model(target, adopted: { adopted += 1 })
        model.chooseImportFile = { self.writeTemporaryPackage(data) }
        let activeBefore = target.snapshot().document.activeProfileID

        model.importFromFile()

        let document = target.snapshot().document
        XCTAssertEqual(document.profiles.map(\.id), ["personal-default", "team-source"])
        XCTAssertEqual(document.activeProfileID, activeBefore)
        let imported = document.profiles[1]
        XCTAssertEqual(imported.notificationMode, .focusMute)
        XCTAssertEqual(imported.badgePolicy?.includeViewIds, [], "an import never counts in the badge")
        XCTAssertEqual(adopted, 1, "the page hands the committed document to the app")
    }

    func testImportRejectsAnUnreadablePackageWithAReason() {
        let model = model()
        model.chooseImportFile = { self.writeTemporaryPackage(Data("not a package".utf8)) }
        model.importFromFile()
        XCTAssertTrue(model.message?.contains("could not be read") == true)
        XCTAssertEqual(model.profiles.count, 1)
    }

    func testImportNeverReplacesAnExistingProfileAndGetsAFreeIdentifier() throws {
        let source = store()
        let snapshot = source.snapshot()
        _ = try source.createProfile(
            ProfileDraft(id: "team-source", name: "Team Source", kind: .team, members: ["alice"]),
            expectedRevision: snapshot.revision
        )
        let data = try source.exportPackage(profileID: "team-source")

        let target = try otherStore()
        let targetSnapshot = target.snapshot()
        _ = try target.createProfile(
            ProfileDraft(id: "team-source", name: "Mine", kind: .personal),
            expectedRevision: targetSnapshot.revision
        )

        let model = model(target)
        model.chooseImportFile = { self.writeTemporaryPackage(data) }
        model.importFromFile()

        let ids = target.snapshot().document.profiles.map(\.id)
        XCTAssertEqual(ids.filter { $0 == "team-source" }.count, 1, "the existing profile is left alone")
        XCTAssertTrue(ids.contains("team-source-imported"), "the import lands beside it with a free id")
    }

    func testExportWritesAPackageThatImportsBack() throws {
        let source = store()
        let snapshot = source.snapshot()
        _ = try source.createProfile(
            ProfileDraft(id: "team-source", name: "Team Source", kind: .team, members: ["alice"]),
            expectedRevision: snapshot.revision
        )
        let model = model(source)
        var written: URL?
        model.chooseExportFile = { id in
            let url = self.directory.appendingPathComponent("\(id).ghpr-profile.json")
            written = url
            return url
        }

        model.export("team-source")

        let exported = try XCTUnwrap(written)
        XCTAssertTrue(model.message?.contains("Exported") == true)
        let target = try otherStore()
        let back = try target.importProfile(try Data(contentsOf: exported))
        XCTAssertEqual(back.importedID, "team-source")
        XCTAssertEqual(target.snapshot().document.profiles.count, 2)
    }

    // MARK: - Draft mapping

    func testMembersAreSplitOnCommasAndSpacesAndDeduplicatedByEmptiness() {
        XCTAssertEqual(ProfileFormDraft.parseMembers(" alice, bob  ,carol\n dave "), ["alice", "bob", "carol", "dave"])
        XCTAssertEqual(ProfileFormDraft.parseMembers("   "), [])
    }

    func testBlankOptionalFieldsBecomeNil() {
        var draft = ProfileFormDraft()
        draft.id = "  spaced  "
        draft.name = " Name "
        draft.icon = "  "
        draft.accent = "  green "
        let profileDraft = draft.asProfileDraft()
        XCTAssertEqual(profileDraft.id, "spaced")
        XCTAssertEqual(profileDraft.name, "Name")
        XCTAssertNil(profileDraft.icon)
        XCTAssertEqual(profileDraft.accent, "green")
    }

    private func writeTemporaryPackage(_ data: Data) -> URL {
        let url = directory.appendingPathComponent("package-\(UUID().uuidString).json")
        try? data.write(to: url)
        return url
    }
}

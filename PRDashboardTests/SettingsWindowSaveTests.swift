import XCTest
@testable import PRDashboard

/// The Settings window's single Save writes two drafts over one file: the Views catalog and the
/// team roster. These tests are about the three things that can go wrong when it does — a draft
/// that is not valid, a file that moved under a draft, and one page's own write looking like
/// somebody else's — and about the one thing that must never happen: a refusal that silently
/// dropped the draft, or a write that landed half of the click.
@MainActor
final class SettingsWindowSaveTests: XCTestCase {

    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("window-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    // MARK: - Harness

    private func store() -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    private func seed(into store: ProfileStore) throws {
        try store.applyProfiles(
            ProfilesDocument(
                activeProfileID: "team-sampleorg",
                profiles: [
                    Profile(id: "personal-default", name: "Personal", kind: .personal),
                    Profile(
                        id: "team-sampleorg",
                        name: "SampleOrg",
                        kind: .team,
                        teamContext: TeamContext(
                            memberSource: .hybrid,
                            members: [TeamMemberEntry(login: "ann")],
                            githubTeam: GitHubTeamCache(org: "sampleorg", slug: "gateway")
                        )
                    )
                ]
            ),
            expectedRevision: 0
        )
    }

    private func rosterModel(_ store: ProfileStore) -> SettingsTeamMembersModel {
        let model = SettingsTeamMembersModel(store: store, now: { self.now })
        model.reload()
        return model
    }

    private func catalogModel(_ store: ProfileStore, pinnedTo id: String? = "team-sampleorg") -> SettingsViewsModel {
        SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { id }))
    }

    /// The wiring the window installs, called exactly as `SettingsView.onAppear` does so the test
    /// exercises the production function rather than a copy of it.
    private func wire(_ views: SettingsViewsModel, _ team: SettingsTeamMembersModel) {
        SettingsWindowSave.installReceipts(views: views, team: team)
    }

    private func wire(
        _ views: SettingsViewsModel,
        _ team: SettingsTeamMembersModel,
        _ profiles: ProfileSettingsModel
    ) {
        SettingsWindowSave.installReceipts(views: views, team: team, profiles: profiles)
    }

    private func profileModel(_ store: ProfileStore) -> ProfileSettingsModel {
        let model = ProfileSettingsModel(store: store)
        model.reload()
        return model
    }

    private func writeTemporaryPackage(_ data: Data) -> URL {
        let url = directory.appendingPathComponent("package-\(UUID().uuidString).json")
        try? data.write(to: url)
        return url
    }

    private func store(in directory: URL) -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    private func freshDirectory(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("window-save-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A committed, valid new view: the shortest way to a dirty catalog that would really save.
    private func dirtCatalog(_ model: SettingsViewsModel, named name: String = "Mine") {
        model.beginNewView()
        model.editor?.name = name
        model.editor?.query = "is:open"
        model.commitEditing()
    }

    private func dirtRoster(_ model: SettingsTeamMembersModel, adding login: String = "bob") {
        XCTAssertTrue(model.addMember(login), "adding \(login) should be accepted")
    }

    private func profile(_ store: ProfileStore, _ id: String) -> Profile? {
        store.snapshot().document.profile(id: id)
    }

    private func catalog(_ store: ProfileStore, _ id: String) -> [String] {
        profile(store, id)?.views.map(\.name) ?? []
    }

    private func members(_ store: ProfileStore, _ id: String) -> [String] {
        profile(store, id)?.teamContext?.members.map(\.login) ?? []
    }

    private func cache(_ store: ProfileStore, _ id: String) -> GitHubTeamCache? {
        profile(store, id)?.teamContext?.githubTeam
    }

    private func replaceRoster(_ store: ProfileStore, with logins: [String]) throws -> UInt64 {
        let current = store.snapshot()
        var document = current.document
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-sampleorg" })
        document.profiles[index].teamContext?.members = logins.map { TeamMemberEntry(login: $0) }
        return try store.applyProfiles(document, expectedRevision: current.revision).revision
    }

    // MARK: - The Profiles page shares the same file

    func testACreateOnTheProfilesPageDoesNotMakeADirtyRosterLookStale() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        dirtRoster(team)
        let views = catalogModel(store)
        let profiles = profileModel(store)
        wire(views, team, profiles)

        profiles.beginCreate()
        profiles.updateForm {
            $0.id = "team-ops"
            $0.name = "Team Ops"
        }
        XCTAssertTrue(profiles.violations.isEmpty)
        profiles.saveForm()
        XCTAssertNil(profiles.form, "the create committed")

        XCTAssertNil(
            SettingsWindowSave(views: views, team: team).run(),
            "the roster draft was based on the revision the create replaced, so it must not be stale"
        )
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
        XCTAssertFalse(team.hasChanges)
    }

    func testAnOutsideWriteStillRefusesTheRosterWithProfilesWired() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        dirtRoster(team)
        let views = catalogModel(store)
        let profiles = profileModel(store)
        wire(views, team, profiles)

        let outside = ProfileStore(directory: directory, clock: { self.now })
        var document = outside.snapshot().document
        document.profiles.append(Profile(id: "outside", name: "Outside", kind: .personal))
        _ = try outside.applyProfiles(document, expectedRevision: outside.snapshot().revision)

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann"], "the refused roster was not written")
        XCTAssertTrue(team.hasChanges, "the draft stays in hand")
    }

    func testImportKeepsAnOpenFormAndMovesItsBaseToWhatTheImportReplaced() throws {
        let store = store()
        try seed(into: store)
        let profiles = profileModel(store)
        let package = try store.exportPackage(profileID: "team-sampleorg")
        profiles.chooseImportFile = { self.writeTemporaryPackage(package) }

        profiles.beginCreate()
        profiles.updateForm {
            $0.id = "mine"
            $0.name = "Mine"
        }
        profiles.importFromFile()

        XCTAssertNotNil(profiles.form, "an import appends a profile; it must not close the open form")
        XCTAssertEqual(profiles.form?.name, "Mine", "the typed values survive")

        profiles.saveForm()
        XCTAssertNil(profiles.form, "the form's base advanced with the import")
        let ids = store.snapshot().document.profiles.map(\.id)
        XCTAssertTrue(ids.contains("team-sampleorg-imported"), "the import landed as its own profile")
        XCTAssertTrue(ids.contains("mine"), "and the form's profile saved on top of it")
    }

    func testImportAfterAnOutsideWriteLeavesTheOpenFormStale() throws {
        let store = store()
        try seed(into: store)
        let profiles = profileModel(store)
        let package = try store.exportPackage(profileID: "team-sampleorg")
        profiles.chooseImportFile = { self.writeTemporaryPackage(package) }

        profiles.beginCreate()
        profiles.updateForm {
            $0.id = "mine"
            $0.name = "Mine"
        }

        let outside = ProfileStore(directory: directory, clock: { self.now })
        var document = outside.snapshot().document
        document.profiles.append(Profile(id: "outside", name: "Outside", kind: .personal))
        _ = try outside.applyProfiles(document, expectedRevision: outside.snapshot().revision)

        profiles.importFromFile()
        XCTAssertNotNil(profiles.form)
        XCTAssertTrue(
            store.snapshot().document.profiles.contains { $0.id == "team-sampleorg-imported" },
            "the import really appended; a failed import must fail this test, not pass it"
        )
        XCTAssertTrue(
            profiles.message?.contains("Imported") == true,
            "the page reported a successful import: \(profiles.message ?? "nil")"
        )

        profiles.saveForm()
        XCTAssertNotNil(
            profiles.form,
            "the import replaced a revision this form never saw, so the form still refuses"
        )
        XCTAssertFalse(store.snapshot().document.profiles.contains { $0.id == "mine" })
    }

    // MARK: - Saving what the window owns

    func testWindowSaveWritesTheRosterWhenOnlyTheTeamPageHasADraft() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
        XCTAssertFalse(team.hasChanges)
    }

    func testTeamOnlySaveRecomputesTeamOpsOnceFromTheCommittedRoster() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        var pushes = 0
        wire(views, team)
        SettingsWindowSave.installRosterRefresh(team: team, onSavedViewsChanged: { pushes += 1 })
        dirtRoster(team)

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(pushes, 1, "a Team-only save recomputes the round exactly once")
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
    }

    func testRefusedTeamSaveLeavesTheRoundAsItWas() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        var pushes = 0
        wire(views, team)
        SettingsWindowSave.installRosterRefresh(team: team, onSavedViewsChanged: { pushes += 1 })
        dirtRoster(team)
        // Somebody else replaced the roster after this page loaded, so the save is refused.
        let current = store.snapshot()
        var document = current.document
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-sampleorg" })
        document.profiles[index].teamContext?.members = [TeamMemberEntry(login: "zoe")]
        _ = try store.applyProfiles(document, expectedRevision: current.revision)

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(pushes, 0, "a refused save changes nothing to recompute")
        XCTAssertEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
    }

    func testBothPagesSaveInOneClickWithoutEitherLookingStale() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        dirtCatalog(views)
        let before = store.snapshot().revision

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
        XCTAssertTrue(catalog(store, "team-sampleorg").contains("Mine"))
        let after = store.snapshot().revision
        XCTAssertNotEqual(after, before)
        // One transaction: both pages adopt the revision that transaction produced.
        XCTAssertEqual(team.saveBase, after)
        XCTAssertEqual(views.saveBase, after)
        XCTAssertNotEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertNotEqual(views.errorMessage, SettingsViewsModel.staleDraftMessage)
        XCTAssertFalse(views.hasUnsavedWork)
    }

    func testEachDraftLandsOnTheProfileItWasEditedUnder() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        // The editor was opened for the personal profile; the roster page edits the active one.
        let views = catalogModel(store, pinnedTo: "personal-default")
        dirtRoster(team, adding: "bob")
        dirtCatalog(views, named: "Personal view")

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertTrue(catalog(store, "personal-default").contains("Personal view"))
        XCTAssertEqual(catalog(store, "team-sampleorg"), [], "the roster page never wrote this catalog")
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
    }

    func testACleanRosterPageLeavesTheWindowsOriginalClosePathAlone() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtCatalog(views)
        let before = store.snapshot().revision

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertTrue(catalog(store, "team-sampleorg").contains("Mine"))
        XCTAssertNotEqual(store.snapshot().revision, before)
        // A clean roster page took no part in the save: it never wrote, so it never announced one.
        XCTAssertNil(team.message)
        XCTAssertFalse(team.hasChanges)
    }

    // MARK: - Refusals write nothing and keep both drafts

    func testAnInvalidRosterStopsTheWholeClickAndKeepsTheDraft() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        dirtCatalog(views)
        // A source that needs a team, with the team half blank.
        team.setSlug("")
        let before = store.snapshot().revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(store.snapshot().revision, before, "a refused click must not write either draft")
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann"])
        XCTAssertEqual(catalog(store, "team-sampleorg"), [])
        XCTAssertEqual(team.message, SettingsTeamMembersModel.issues(in: try XCTUnwrap(team.draft)).first)
        XCTAssertTrue(team.hasChanges)
        XCTAssertTrue(views.hasUnsavedWork)
    }

    func testAnInvalidCatalogStopsTheWholeClickOnTheViewsPage() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        dirtCatalog(views)
        // A committed view renamed to blank: no editor is open, and the draft cannot be written.
        let id = try XCTUnwrap(views.draft.first { !$0.isBuiltin }?.id)
        views.rename(id, to: "")
        XCTAssertNil(views.editor)
        let before = store.snapshot().revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .views)

        XCTAssertEqual(store.snapshot().revision, before, "an invalid catalog writes nothing either")
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann"])
        XCTAssertEqual(views.errorMessage, "Nothing was saved: a view has no name.")
        XCTAssertTrue(views.hasUnsavedWork, "the catalog draft is still there to fix")
    }

    func testAnOpenRowStopsTheSaveBeforeAnythingIsWritten() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        views.beginNewView()
        views.editor?.query = "is:open"   // no name: the row cannot commit
        let before = store.snapshot().revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .views)

        XCTAssertNotNil(views.editor)
        XCTAssertFalse(views.editorIssues.isEmpty)
        XCTAssertEqual(store.snapshot().revision, before)
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann"])
        XCTAssertTrue(team.hasChanges)
    }

    func testARosterChangedUnderneathIsRefusedAndTheExternalEditSurvives() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        // Somebody else replaced the roster after this page loaded.
        let current = store.snapshot()
        var document = current.document
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-sampleorg" })
        document.profiles[index].teamContext?.members = [TeamMemberEntry(login: "zoe")]
        let externalRevision = try store.applyProfiles(document, expectedRevision: current.revision).revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(members(store, "team-sampleorg"), ["zoe"])
        XCTAssertEqual(store.snapshot().revision, externalRevision)
        XCTAssertTrue(team.hasChanges)
    }

    func testACatalogChangedUnderneathIsRefusedAndTheExternalEditSurvives() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        dirtCatalog(views)
        // Another writer saved its own view into the same profile.
        let other = catalogModel(store)
        dirtCatalog(other, named: "Theirs")
        XCTAssertTrue(other.saveNow())
        let externalRevision = store.snapshot().revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .views)

        XCTAssertEqual(views.errorMessage, SettingsViewsModel.staleDraftMessage)
        let stored = catalog(store, "team-sampleorg")
        XCTAssertTrue(stored.contains("Theirs"), "the other writer's view must still be there")
        XCTAssertFalse(stored.contains("Mine"), "and this page's draft must not have been written")
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann"])
        XCTAssertEqual(store.snapshot().revision, externalRevision)
        XCTAssertTrue(team.hasChanges)
    }

    func testAViewsSaveInThisWindowHandsItsRevisionToTheRosterPage() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        wire(views, team)
        dirtRoster(team)
        // The Views page saves first, and tells the roster page which pair it wrote.
        dirtCatalog(views)
        XCTAssertTrue(views.saveNow())
        let afterViewsSave = store.snapshot().revision
        XCTAssertEqual(team.saveBase, afterViewsSave, "the roster page follows this window's own write")

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
        XCTAssertNotEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertTrue(catalog(store, "team-sampleorg").contains("Mine"))
        // The roster write owns the roster: the catalog's cache is neither rebuilt nor cleared.
        XCTAssertEqual(cache(store, "team-sampleorg")?.logins, [])
        XCTAssertNil(cache(store, "team-sampleorg")?.lastSyncedAt)
    }

    func testAnExternalRosterEditIsRefusedEvenWhenTheCatalogMovedTheFileFirst() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        dirtRoster(team)
        // Somebody else replaced the roster, and only then was the catalog page opened.
        var document = store.snapshot().document
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-sampleorg" })
        document.profiles[index].teamContext?.members = [TeamMemberEntry(login: "zoe")]
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        let views = catalogModel(store)
        dirtCatalog(views)
        let before = store.snapshot().revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(store.snapshot().revision, before, "nothing may be written on the way out")
        XCTAssertEqual(members(store, "team-sampleorg"), ["zoe"], "the external edit must still be there")
        XCTAssertEqual(catalog(store, "team-sampleorg"), [])
        XCTAssertTrue(views.hasUnsavedWork)
    }

    func testAnExternalWriteToOtherFieldsStillRefusesTheWindowSave() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)
        // Somebody else renames another profile: nothing this page shows changes, and the draft it
        // holds would still write the same roster.
        let current = store.snapshot()
        var document = current.document
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "personal-default" })
        document.profiles[index].name = "Personal (renamed elsewhere)"
        let externalRevision = try store.applyProfiles(document, expectedRevision: current.revision).revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(store.snapshot().revision, externalRevision, "zero writes")
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann"])
        XCTAssertTrue(team.hasChanges)
    }

    func testACleanRosterPageDoesNotBlockTheWindowOnAStaleFile() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        // The file moves after both pages loaded; neither holds a roster draft.
        var document = store.snapshot().document
        document.profiles[0].name = "Personal (renamed)"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        // Nothing was attempted on the roster page, so nothing was refused there.
        XCTAssertNil(team.message)
        XCTAssertFalse(team.hasChanges)
    }

    func testTheWindowSaveTellsTheAppOnceAndOnlyWhenItWrote() throws {
        let store = store()
        try seed(into: store)
        var roundPushes = 0
        let views = SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }),
            onSaved: { roundPushes += 1 }
        )
        let team = rosterModel(store)
        wire(views, team)
        dirtRoster(team)
        dirtCatalog(views)

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())
        XCTAssertEqual(roundPushes, 1, "a written catalog has to reach the surfaces that draw it")

        // A refusal writes nothing, so nothing may be re-read either.
        dirtRoster(team, adding: "cy")
        _ = try replaceRoster(store, with: ["zoe"])
        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)
        XCTAssertEqual(roundPushes, 1)
    }

    // MARK: - Two boundaries: landing page order, and one file per click

    func testAStaleViewsDraftStopsOnViewsBeforeAnInvalidRoster() throws {
        let store = store()
        try seed(into: store)
        let views = catalogModel(store)          // base at the seeded revision
        dirtCatalog(views)                        // Views dirty and valid
        let advanced = try replaceRoster(store, with: ["ann", "bob"])  // external write moves the file
        let team = rosterModel(store)             // loaded at the new revision, so not stale itself
        team.setOrg("")                           // a hybrid team needs an org: the roster is invalid
        XCTAssertFalse(team.issues.isEmpty, "the roster has to be invalid for this case to mean anything")
        wire(views, team)

        let tab = SettingsWindowSave(views: views, team: team).run()

        XCTAssertEqual(tab, .views, "a stale Views draft beats an invalid roster: stop on the earlier page")
        // Zero writes: the external write is still newest, and nothing below it was applied.
        XCTAssertEqual(store.snapshot().revision, advanced)
        XCTAssertEqual(members(store, "team-sampleorg"), ["ann", "bob"])
        // Both drafts survive.
        XCTAssertEqual(views.draft.map(\.name), ["Mine"])
        XCTAssertFalse(team.issues.isEmpty)
        // The refusal is the Views page's own stale sentence; the roster never wrote a message.
        XCTAssertEqual(views.errorMessage, SettingsViewsModel.staleDraftMessage)
        XCTAssertNil(team.message)
    }

    func testTwoDifferentFilesWithIdenticalBytesRefuseTogetherAndKeepBothDrafts() throws {
        let dirA = try freshDirectory("a")
        let dirB = try freshDirectory("b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let storeA = store(in: dirA)
        let storeB = store(in: dirB)
        try seed(into: storeA)
        try seed(into: storeB)
        XCTAssertEqual(storeA.snapshot().revision, storeB.snapshot().revision,
                       "the two files start byte-identical, so an equal revision proves nothing")

        let views = catalogModel(storeA)
        let team = rosterModel(storeB)
        dirtCatalog(views)
        dirtRoster(team)
        wire(views, team)
        XCTAssertFalse(SettingsViewsModel.sameProfilesFile(views.profilesFileURL, team.profilesFileURL))

        let revA = storeA.snapshot().revision
        let revB = storeB.snapshot().revision
        let tab = SettingsWindowSave(views: views, team: team).run()

        XCTAssertEqual(tab, .views)
        // Neither file is written.
        XCTAssertEqual(storeA.snapshot().revision, revA)
        XCTAssertEqual(storeB.snapshot().revision, revB)
        XCTAssertEqual(catalog(storeA, "team-sampleorg"), [])
        XCTAssertEqual(members(storeB, "team-sampleorg"), ["ann"])
        // Neither page's base moved.
        XCTAssertEqual(views.saveBase, revA)
        XCTAssertEqual(team.saveBase, revB)
        // Both drafts survive.
        XCTAssertEqual(views.draft.map(\.name), ["Mine"])
        XCTAssertTrue(team.hasChanges)
        // A distinct reason, not the stale sentence, so nobody is told to Reload.
        XCTAssertEqual(views.errorMessage, SettingsWindowSave.crossFileMessage)
        XCTAssertNotEqual(views.errorMessage, SettingsViewsModel.staleDraftMessage)
        XCTAssertNil(team.message)
    }

    func testOnlyTheRosterDraftOnADifferentFileStillWritesItsOwnFile() throws {
        let dirA = try freshDirectory("a")
        let dirB = try freshDirectory("b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let storeA = store(in: dirA)
        let storeB = store(in: dirB)
        try seed(into: storeA)
        try seed(into: storeB)
        let views = catalogModel(storeA)
        let team = rosterModel(storeB)
        dirtRoster(team)                 // only the roster is dirty
        wire(views, team)
        let revA = storeA.snapshot().revision

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(members(storeB, "team-sampleorg"), ["ann", "bob"], "the roster reaches its own file")
        XCTAssertEqual(storeA.snapshot().revision, revA, "the Views file is left alone")
        XCTAssertEqual(views.saveBase, revA, "the Views base does not move on the roster's write")
    }

    func testOnlyTheViewsDraftOnADifferentFileStillWritesItsOwnFile() throws {
        let dirA = try freshDirectory("a")
        let dirB = try freshDirectory("b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let storeA = store(in: dirA)
        let storeB = store(in: dirB)
        try seed(into: storeA)
        try seed(into: storeB)
        let views = catalogModel(storeA)
        let team = rosterModel(storeB)
        dirtCatalog(views)               // only the Views page is dirty
        wire(views, team)
        let revB = storeB.snapshot().revision

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(catalog(storeA, "team-sampleorg").last, "Mine", "the catalog reaches its own file")
        XCTAssertEqual(storeB.snapshot().revision, revB, "the Team file is left alone")
        XCTAssertEqual(team.saveBase, revB, "the Team base does not move on the Views write")
    }
}

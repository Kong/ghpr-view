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
                activeProfileID: "team-kong",
                profiles: [
                    Profile(id: "personal-default", name: "Personal", kind: .personal),
                    Profile(
                        id: "team-kong",
                        name: "Kong",
                        kind: .team,
                        teamContext: TeamContext(
                            memberSource: .hybrid,
                            members: [TeamMemberEntry(login: "ann")],
                            githubTeam: GitHubTeamCache(org: "kong", slug: "gateway")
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

    private func catalogModel(_ store: ProfileStore, pinnedTo id: String? = "team-kong") -> SettingsViewsModel {
        SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { id }))
    }

    /// The wiring `SettingsView.onAppear` installs: this window's two pages hand each other the
    /// pair their own write saw. Nothing else advances a base.
    private func wire(_ views: SettingsViewsModel, _ team: SettingsTeamMembersModel) {
        team.onOwnWrite = { before, written in views.adoptOwnWrite(from: before, to: written) }
        views.onOwnWrite = { before, written in team.adoptOwnWrite(from: before, to: written) }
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
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-kong" })
        document.profiles[index].teamContext?.members = logins.map { TeamMemberEntry(login: $0) }
        return try store.applyProfiles(document, expectedRevision: current.revision).revision
    }

    // MARK: - Saving what the window owns

    func testWindowSaveWritesTheRosterWhenOnlyTheTeamPageHasADraft() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtRoster(team)

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertEqual(members(store, "team-kong"), ["ann", "bob"])
        XCTAssertFalse(team.hasChanges)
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

        XCTAssertEqual(members(store, "team-kong"), ["ann", "bob"])
        XCTAssertTrue(catalog(store, "team-kong").contains("Mine"))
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
        XCTAssertEqual(catalog(store, "team-kong"), [], "the roster page never wrote this catalog")
        XCTAssertEqual(members(store, "team-kong"), ["ann", "bob"])
    }

    func testACleanRosterPageLeavesTheWindowsOriginalClosePathAlone() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        let views = catalogModel(store)
        dirtCatalog(views)
        let before = store.snapshot().revision

        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        XCTAssertTrue(catalog(store, "team-kong").contains("Mine"))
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
        XCTAssertEqual(members(store, "team-kong"), ["ann"])
        XCTAssertEqual(catalog(store, "team-kong"), [])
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
        XCTAssertEqual(members(store, "team-kong"), ["ann"])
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
        XCTAssertEqual(members(store, "team-kong"), ["ann"])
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
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-kong" })
        document.profiles[index].teamContext?.members = [TeamMemberEntry(login: "zoe")]
        let externalRevision = try store.applyProfiles(document, expectedRevision: current.revision).revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(members(store, "team-kong"), ["zoe"])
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
        let stored = catalog(store, "team-kong")
        XCTAssertTrue(stored.contains("Theirs"), "the other writer's view must still be there")
        XCTAssertFalse(stored.contains("Mine"), "and this page's draft must not have been written")
        XCTAssertEqual(members(store, "team-kong"), ["ann"])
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

        XCTAssertEqual(members(store, "team-kong"), ["ann", "bob"])
        XCTAssertNotEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertTrue(catalog(store, "team-kong").contains("Mine"))
        // The roster write owns the roster: the catalog's cache is neither rebuilt nor cleared.
        XCTAssertEqual(cache(store, "team-kong")?.logins, [])
        XCTAssertNil(cache(store, "team-kong")?.lastSyncedAt)
    }

    func testAnExternalRosterEditIsRefusedEvenWhenTheCatalogMovedTheFileFirst() throws {
        let store = store()
        try seed(into: store)
        let team = rosterModel(store)
        dirtRoster(team)
        // Somebody else replaced the roster, and only then was the catalog page opened.
        var document = store.snapshot().document
        let index = try XCTUnwrap(document.profiles.firstIndex { $0.id == "team-kong" })
        document.profiles[index].teamContext?.members = [TeamMemberEntry(login: "zoe")]
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        let views = catalogModel(store)
        dirtCatalog(views)
        let before = store.snapshot().revision

        XCTAssertEqual(SettingsWindowSave(views: views, team: team).run(), .team)

        XCTAssertEqual(team.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(store.snapshot().revision, before, "nothing may be written on the way out")
        XCTAssertEqual(members(store, "team-kong"), ["zoe"], "the external edit must still be there")
        XCTAssertEqual(catalog(store, "team-kong"), [])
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
        XCTAssertEqual(members(store, "team-kong"), ["ann"])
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
            store: ProfileViewsStore(store: store, profileID: { "team-kong" }),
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
}

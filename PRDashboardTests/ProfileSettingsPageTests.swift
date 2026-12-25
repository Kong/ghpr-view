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

    func testWorkspaceSavesAllProfileSectionsInOneRevision() throws {
        let store = store()
        let initial = store.snapshot()
        _ = try store.createProfile(
            ProfileDraft(id: "team", name: "Team", kind: .team, members: ["alice"]),
            expectedRevision: initial.revision
        )
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.selectProfile("team"))
        let before = store.snapshot()
        let activeBefore = before.document.activeProfileID

        model.updateDraft { draft in
            draft.basics.name = "Team Renamed"
            draft.basics.icon = "person.3"
            draft.basics.notificationMode = .focusMute
            draft.team?.context.members.append(TeamMemberEntry(login: "bob"))
            draft.views = RecommendedViews.applying(to: draft.views, preset: .team)
            draft.advanced.badgePolicy = BadgePolicy(includeViewIds: [BuiltinViews.blockedID])
            draft.advanced.inactiveBehavior.polling = .continue
            draft.advanced.defaultBlockerRules.staleHours = 36
        }

        XCTAssertEqual(model.dirtySections, [.basics, .team, .views, .advanced])
        var writes: [(UInt64, UInt64)] = []
        model.onOwnWrite = { before, written in writes.append((before, written)) }
        XCTAssertTrue(model.save())
        let after = store.snapshot()
        let saved = try XCTUnwrap(after.document.profile(id: "team"))
        XCTAssertNotEqual(after.revision, before.revision)
        XCTAssertEqual(writes.count, 1, "one Save reports one profile transaction")
        XCTAssertEqual(writes.first?.0, before.revision)
        XCTAssertEqual(writes.first?.1, after.revision)
        XCTAssertEqual(after.document.activeProfileID, activeBefore, "editing never activates another profile")
        XCTAssertEqual(saved.name, "Team Renamed")
        XCTAssertEqual(saved.icon, "person.3")
        XCTAssertEqual(saved.notificationMode, .focusMute)
        XCTAssertEqual(saved.teamContext?.members.map(\.login), ["alice", "bob"])
        XCTAssertEqual(saved.views, model.draft?.views)
        XCTAssertEqual(saved.badgePolicy?.includeViewIds, [BuiltinViews.blockedID])
        XCTAssertEqual(saved.inactiveBehavior.polling, .continue)
        XCTAssertEqual(saved.defaultBlockerRules.staleHours, 36)
        XCTAssertFalse(model.hasUnsavedWork)
    }

    func testWorkspaceRecommendedViewsUseTheCurrentTeamAndBlockerDraft() throws {
        let store = store()
        _ = try store.createProfile(
            ProfileDraft(id: "team", name: "Team", kind: .team, members: ["alice"]),
            expectedRevision: store.snapshot().revision
        )
        let workspace = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(workspace.selectProfile("team"))
        let rules = BlockerRules(staleHours: 12, unassignedReviewHours: 6)
        let team = TeamContext(
            memberSource: .githubTeam,
            members: [TeamMemberEntry(login: "backup")],
            githubTeam: GitHubTeamCache(org: "new-org", slug: "new-team")
        )
        workspace.updateDraft { draft in
            draft.advanced.defaultBlockerRules = rules
            draft.team = TeamDraft(context: team)
        }

        let context = try XCTUnwrap(workspace.recommendedViewsContext)
        XCTAssertEqual(context.defaultBlockerRules, rules)
        XCTAssertEqual(context.team, team)

        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team" }))
        XCTAssertTrue(views.applyRecommendedViews(context: context))
        let unassigned = try XCTUnwrap(views.draft.first { $0.id == BuiltinViews.unassignedID })
        let blocked = try XCTUnwrap(views.draft.first { $0.id == BuiltinViews.blockedID })
        XCTAssertEqual(unassigned.blockerRules.unassignedReviewHours, 6)
        XCTAssertEqual(blocked.blockerRules.staleHours, 12)
        XCTAssertEqual(blocked.teamScope, SavedViewTeamScope(org: "new-org", teamSlug: "new-team"))
    }

    func testGitHubTeamDraftUsesManualFallbackAfterSyncFailureAndKeepsSourceWhenAdding() {
        let context = TeamContext(
            memberSource: .githubTeam,
            members: [TeamMemberEntry(login: "backup")],
            githubTeam: GitHubTeamCache(
                org: "sampleorg",
                slug: "gateway",
                lastSyncedAt: now,
                logins: ["cached"],
                lastFailure: TeamSyncFailure(reason: "403 Forbidden", at: now)
            )
        )

        XCTAssertEqual(ProfileTeamRosterEditing.visibleLogins(in: context, now: now), ["backup"])
        let updated = ProfileTeamRosterEditing.addingMember("new-backup", to: context)
        XCTAssertEqual(updated?.memberSource, .githubTeam)
        XCTAssertEqual(updated?.members.map(\.login), ["backup", "new-backup"])
    }

    func testWorkspaceSaveRefusalKeepsDraftWhenTargetWasDeleted() throws {
        let store = store()
        let initial = store.snapshot()
        _ = try store.createProfile(
            ProfileDraft(id: "team", name: "Team", kind: .team, members: ["alice"]),
            expectedRevision: initial.revision
        )
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.selectProfile("team"))
        model.updateDraft { $0.basics.name = "Still typed" }
        let retainedDraft = model.draft

        var document = store.snapshot().document
        document.profiles.removeAll { $0.id == "team" }
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        XCTAssertFalse(model.save())
        XCTAssertEqual(model.draft, retainedDraft)
        XCTAssertTrue(model.hasUnsavedWork)
        XCTAssertNil(store.snapshot().document.profile(id: "team"))
    }

    func testWorkspaceTemplateCreationCommitsOnceWithoutActivatingTheNewProfile() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let activeBefore = store.snapshot().document.activeProfileID
        model.prepareToCreate()
        let outcome = try XCTUnwrap(
            ProfileTemplateFactory.make(kind: .focusMode, input: ProfileTemplateInput(name: "Quiet"))
        )
        let revisionBefore = store.snapshot().revision
        var writes: [(UInt64, UInt64)] = []
        model.onOwnWrite = { before, written in writes.append((before, written)) }

        XCTAssertEqual(try model.create(outcome), outcome.id)
        let snapshot = store.snapshot()
        let created = try XCTUnwrap(snapshot.document.profile(id: outcome.id))
        XCTAssertNotEqual(snapshot.revision, revisionBefore)
        XCTAssertEqual(writes.count, 1, "creation reports one profile transaction")
        XCTAssertEqual(writes.first?.0, revisionBefore)
        XCTAssertEqual(writes.first?.1, snapshot.revision)
        XCTAssertEqual(snapshot.document.activeProfileID, activeBefore)
        XCTAssertEqual(model.selectedProfileID, outcome.id)
        XCTAssertEqual(created.notificationMode, .focusMute)
        XCTAssertEqual(created.badgePolicy, ProfileTemplateFactory.focusBadgePolicy)
    }

    func testBlankPersonalDailyTemplateCreatesBesideTheSeedProfile() throws {
        let store = store()
        let before = store.snapshot()
        let activeBefore = before.document.activeProfileID
        let form = ProfileTemplateFormModel(
            takenNames: Set(before.document.profiles.map(\.name)),
            takenIdentifiers: Set(before.document.profiles.map(\.id))
        )
        XCTAssertTrue(form.canCreate, "a blank name must not be blocked by the seed profile")
        let outcome = try XCTUnwrap(form.outcome())
        XCTAssertEqual(outcome.name, form.effectiveName)
        XCTAssertEqual(outcome.id, form.effectiveIdentifier)
        XCTAssertEqual(outcome.name, "Personal Daily (2)")
        XCTAssertEqual(outcome.id, "personal-daily-2")

        let model = ProfilesSettingsWorkspaceModel(store: store)
        model.prepareToCreate()
        XCTAssertEqual(try model.create(outcome), outcome.id)

        let snapshot = store.snapshot()
        XCTAssertNotEqual(snapshot.revision, before.revision)
        XCTAssertEqual(
            snapshot.document.profiles.map(\.name),
            ["Personal Daily", form.effectiveName],
            "what the form previewed is what was persisted"
        )
        XCTAssertEqual(
            snapshot.document.profiles.map(\.id),
            [ProfilesDocument.defaultProfileID, form.effectiveIdentifier]
        )
        XCTAssertEqual(snapshot.document.activeProfileID, activeBefore)
    }

    func testExplicitDuplicateNameFromTemplateIsStillRefusedByTheStore() throws {
        let store = store()
        let before = store.snapshot()
        let form = ProfileTemplateFormModel(
            takenNames: Set(before.document.profiles.map(\.name)),
            takenIdentifiers: Set(before.document.profiles.map(\.id))
        )
        form.name = "Personal Daily"
        form.identifier = "my-daily"
        let outcome = try XCTUnwrap(form.outcome())
        XCTAssertEqual(outcome.name, "Personal Daily", "typed text is never silently renamed")

        let model = ProfilesSettingsWorkspaceModel(store: store)
        model.prepareToCreate()
        XCTAssertThrowsError(try model.create(outcome)) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected a duplicateName refusal, got \(error)")
            }
            XCTAssertTrue(violations.contains(.duplicateName("Personal Daily")))
        }
        XCTAssertEqual(store.snapshot(), before, "a refused creation writes nothing")
    }

    func testPrepareToCreateReturnsTheSnapshotItsCreateRevisionComesFrom() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        // A second writer adds a profile after the Settings window loaded its list.
        let other = ProfileStore(directory: directory, clock: { self.now })
        _ = try other.createProfile(
            ProfileDraft(id: "focus-mode", name: "Focus Mode", kind: .personal),
            expectedRevision: other.snapshot().revision
        )
        XCTAssertFalse(model.profiles.contains { $0.id == "focus-mode" },
                       "precondition: the open window still shows the old list")

        let snapshot = model.prepareToCreate()
        XCTAssertTrue(snapshot.document.profiles.contains { $0.id == "focus-mode" },
                      "the form's taken sets come from the same snapshot as its revision")
        let form = ProfileTemplateFormModel(
            takenNames: Set(snapshot.document.profiles.map(\.name)),
            takenIdentifiers: Set(snapshot.document.profiles.map(\.id))
        )
        form.kind = .focusMode
        let outcome = try XCTUnwrap(form.outcome())
        XCTAssertEqual(outcome.name, "Focus Mode (2)")
        XCTAssertEqual(outcome.id, "focus-mode-2")
        XCTAssertEqual(try model.create(outcome), outcome.id)
    }

    func testCLIProfileEditReloadsCleanSettingsAndPreservesADirtyDraft() throws {
        let store = store()
        let workspace = ProfilesSettingsWorkspaceModel(store: store)
        let navigation = SettingsNavigation()
        navigation.hasUnsavedWorkspaceWork = { workspace.hasUnsavedWork }
        navigation.reloadAfterExternalProfileWrite = { workspace.reload() }
        let profileID = try XCTUnwrap(workspace.selectedProfileID)

        func renameThroughCLI(to name: String) {
            let response = ProfilesService.respond(
                to: LocalAPIRequest(
                    command: .profileUpdate,
                    profileID: profileID,
                    expectedRevision: store.snapshot().revision,
                    profileName: name
                ),
                command: .profileUpdate,
                store: store,
                prs: { .init(pullRequests: [], openSetComplete: false) },
                onProfilesWritten: { _ in navigation.profileStoreDidChange() }
            )
            XCTAssertTrue(response.ok)
        }

        renameThroughCLI(to: "CLI name")
        XCTAssertEqual(workspace.selectedProfileID, profileID)
        XCTAssertEqual(workspace.draft?.basics.name, "CLI name")
        XCTAssertFalse(workspace.hasUnsavedWork)

        workspace.updateDraft { $0.basics.name = "Unsaved name" }
        renameThroughCLI(to: "New CLI name")
        let written = store.snapshot()
        XCTAssertEqual(workspace.draft?.basics.name, "Unsaved name")
        XCTAssertTrue(workspace.hasUnsavedWork)
        XCTAssertFalse(workspace.save(), "the old draft must not adopt the CLI write's revision")
        XCTAssertEqual(store.snapshot(), written)

        workspace.discard()
        XCTAssertEqual(workspace.draft?.basics.name, "New CLI name")
    }

    func testReloadDoesNotAdvanceAnOpenTemplateRevision() throws {
        let store = store()
        let workspace = ProfilesSettingsWorkspaceModel(store: store)
        let original = workspace.prepareToCreate()
        let outcome = try XCTUnwrap(
            ProfileTemplateFactory.make(kind: .focusMode, input: .init(name: "My Focus"))
        )
        let written = try store.createProfile(
            ProfileDraft(id: "cli-profile", name: "CLI Profile", kind: .personal),
            expectedRevision: original.revision
        )

        workspace.reload()
        XCTAssertTrue(workspace.profiles.contains { $0.id == "cli-profile" })
        XCTAssertThrowsError(try workspace.create(outcome)) { error in
            guard case ProfilesStoreError.revisionConflict = error else {
                return XCTFail("expected the original create revision to conflict, got \(error)")
            }
        }
        XCTAssertEqual(store.snapshot(), written)

        workspace.prepareToCreate()
        XCTAssertEqual(try workspace.create(outcome), outcome.id)
    }

    // MARK: - Per-view refresh policy edited from Advanced

    func testWorkspaceRefusesAnInvalidEditedViewWithoutWritingTheProfilesFile() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let profileID = try XCTUnwrap(model.selectedProfileID)
        let customView = SavedViewDefinition(
            id: "settings-test-search",
            name: "Settings test search",
            kind: .search,
            source: SavedViewSource(query: "is:open")
        )
        model.updateDraft { $0.views.append(customView) }
        XCTAssertTrue(model.save(), "The valid view is saved before it is made invalid")

        let file = store.fileURL
        let seeded = try Data(contentsOf: file)
        let revision = store.snapshot().revision
        let viewIndex = try XCTUnwrap(model.draft?.views.firstIndex { $0.id == customView.id })
        model.updateDraft { draft in
            draft.views[viewIndex].name = ""
        }

        XCTAssertFalse(model.save(), "The Profiles workspace refuses a blank view name")
        XCTAssertEqual(try Data(contentsOf: file), seeded, "A refused catalog must not rewrite profiles.json")
        XCTAssertEqual(store.snapshot().revision, revision)
        XCTAssertEqual(
            model.draft?.views.first { $0.id == customView.id }?.name,
            "",
            "The invalid value stays in the draft so it can be corrected"
        )
        XCTAssertEqual(model.message, "Nothing was saved: a view has no name.")
        XCTAssertTrue(model.hasUnsavedWork)
        XCTAssertEqual(store.snapshot().document.profile(id: profileID)?.views.first { $0.id == customView.id }?.name,
                       customView.name)
    }

    func testWorkspaceRefreshPolicyStaysInViewsDraftUntilOneSave() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let profileID = try XCTUnwrap(model.selectedProfileID)
        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { profileID }))
        let beforeRevision = store.snapshot().revision

        views.updateRefreshPolicy(BuiltinViews.authoredID) { policy in
            policy.mode = .background
            policy.intervalSeconds = 600
            policy.maxItems = 80
        }
        model.updateDraft { $0.views = views.draft }
        XCTAssertNotEqual(
            store.snapshot().document.profile(id: profileID)?.views
                .first { $0.id == BuiltinViews.authoredID }?.refreshPolicy,
            views.draft.first { $0.id == BuiltinViews.authoredID }?.refreshPolicy,
            "nothing is committed before Save"
        )

        var writes: [(UInt64, UInt64)] = []
        var refreshes = 0
        model.onOwnWrite = { before, written in writes.append((before, written)) }
        model.onProfileCommitted = { refreshes += 1 }
        XCTAssertTrue(model.save())
        let after = store.snapshot()
        let saved = try XCTUnwrap(
            after.document.profile(id: profileID)?.views.first { $0.id == BuiltinViews.authoredID }
        )
        XCTAssertEqual(saved.refreshPolicy.mode, .background)
        XCTAssertEqual(saved.refreshPolicy.intervalSeconds, 600)
        XCTAssertEqual(saved.refreshPolicy.maxItems, 80)
        XCTAssertNotEqual(after.revision, beforeRevision)
        XCTAssertEqual(writes.count, 1, "the refresh policy rides the same Save transaction")
        XCTAssertEqual(writes.first?.1, after.revision)
        XCTAssertEqual(refreshes, 1, "a committed profile edit starts one local refresh")
        XCTAssertFalse(model.hasUnsavedWork)
    }

    func testWorkspaceRefusesRefreshPolicyOutsideExistingLimitsAndKeepsDraft() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let profileID = try XCTUnwrap(model.selectedProfileID)
        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { profileID }))
        let before = store.snapshot()

        views.updateRefreshPolicy(BuiltinViews.authoredID) { policy in
            policy.intervalSeconds = ViewRefreshPolicy.minimumIntervalSeconds - 1
            policy.maxItems = ViewRefreshPolicy.maxItemsRange.upperBound + 1
        }
        model.updateDraft { $0.views = views.draft }
        XCTAssertEqual(views.windowDraft(), .refused)
        var refreshes = 0
        model.onProfileCommitted = { refreshes += 1 }
        XCTAssertFalse(model.save())
        XCTAssertTrue(model.message?.contains("at least \(ViewRefreshPolicy.minimumIntervalSeconds) seconds") == true)
        XCTAssertEqual(
            model.draft?.views.first { $0.id == BuiltinViews.authoredID }?.refreshPolicy.intervalSeconds,
            ViewRefreshPolicy.minimumIntervalSeconds - 1,
            "the refused value stays on screen"
        )
        XCTAssertEqual(store.snapshot().revision, before.revision, "a refused policy writes nothing")
        XCTAssertTrue(model.hasUnsavedWork)
        XCTAssertEqual(refreshes, 0, "a refused edit does not refresh")
    }

    func testWorkspaceNoOpSaveDoesNotStartALocalRefresh() {
        let model = ProfilesSettingsWorkspaceModel(store: store())
        var refreshes = 0
        model.onProfileCommitted = { refreshes += 1 }

        XCTAssertTrue(model.save())
        XCTAssertEqual(refreshes, 0)
    }

    private func writeLegacyRefreshPolicyFixture(to store: ProfileStore) throws -> SavedViewDefinition {
        var legacy = SavedViewDefinition(
            id: "legacy-view",
            name: "Legacy",
            kind: .search,
            source: SavedViewSource(query: "is:open")
        )
        legacy.refreshPolicy = ViewRefreshPolicy(mode: .background, intervalSeconds: 30, maxItems: 500)
        let document = ProfilesDocument(
            activeProfileID: "team-sampleorg",
            profiles: [
                Profile(
                    id: "team-sampleorg",
                    name: "SampleOrg",
                    kind: .team,
                    views: [legacy],
                    teamContext: TeamContext(
                        memberSource: .manual,
                        members: [TeamMemberEntry(login: "alice")]
                    )
                )
            ]
        )
        try ProfilesCodec.encode(document).write(to: store.fileURL, options: .atomic)
        let snapshot = store.snapshot()
        XCTAssertNil(snapshot.problem)
        XCTAssertEqual(snapshot.document.schemaVersion, 2)
        XCTAssertEqual(snapshot.document.profile(id: "team-sampleorg")?.views.first?.refreshPolicy, legacy.refreshPolicy)
        return legacy
    }

    func testWorkspaceProfileRenameKeepsUntouchedLegacyRefreshPolicy() throws {
        let store = store()
        let legacy = try writeLegacyRefreshPolicyFixture(to: store)
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertEqual(model.selectedProfileID, "team-sampleorg")

        model.updateDraft { draft in
            draft.basics.name = "SampleOrg Renamed"
            draft.team?.context.members.append(TeamMemberEntry(login: "bob"))
        }
        XCTAssertTrue(model.save())

        let saved = try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg"))
        XCTAssertEqual(saved.name, "SampleOrg Renamed")
        XCTAssertEqual(saved.teamContext?.members.map(\.login), ["alice", "bob"])
        XCTAssertEqual(saved.views.first { $0.id == legacy.id }?.refreshPolicy, legacy.refreshPolicy)
    }

    func testWindowSaveContinuesPastUntouchedLegacyRefreshPolicy() throws {
        let store = store()
        let legacy = try writeLegacyRefreshPolicyFixture(to: store)
        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let team = SettingsTeamMembersModel(store: store, now: { self.now })
        team.reload()

        XCTAssertEqual(views.windowDraft(), .nothingToSave)
        XCTAssertTrue(team.addMember("bob"))
        XCTAssertNil(SettingsWindowSave(views: views, team: team).run())

        let saved = try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg"))
        XCTAssertEqual(saved.teamContext?.members.map(\.login), ["alice", "bob"])
        XCTAssertEqual(saved.views.first { $0.id == legacy.id }?.refreshPolicy, legacy.refreshPolicy)
    }

    func testViewsEditorSavesOtherFieldsWithUntouchedLegacyRefreshPolicy() throws {
        let store = store()
        let legacy = try writeLegacyRefreshPolicyFixture(to: store)
        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))

        views.beginEdit(legacy.id)
        views.editor?.name = "Renamed Legacy"
        views.commitEditing()
        XCTAssertNil(views.editor, "\(views.editorIssues)")
        XCTAssertTrue(views.saveNow())

        let saved = try XCTUnwrap(
            store.snapshot().document.profile(id: "team-sampleorg")?.views.first { $0.id == legacy.id }
        )
        XCTAssertEqual(saved.name, "Renamed Legacy")
        XCTAssertEqual(saved.refreshPolicy, legacy.refreshPolicy)
    }

    func testMakeActiveUsesTheSharedProfileActivationReceipt() throws {
        let store = store()
        let initial = store.snapshot()
        let created = try store.createProfile(
            ProfileDraft(id: "team", name: "Team", kind: .team, members: ["alice"]),
            expectedRevision: initial.revision
        )
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.selectProfile("team"))
        var activations = 0
        model.profileActivator = { profileID in
            do {
                return try ProfileSwitch.commit(profileID, in: store) { activations += 1 }
            } catch {
                return nil
            }
        }

        XCTAssertTrue(model.activateSelectedProfile())
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(model.activeProfileID, "team")
        XCTAssertEqual(model.draft?.baseRevision, store.snapshot().revision)
        XCTAssertNotEqual(created.revision, store.snapshot().revision)
    }

    private func promptContext(from prompt: String) throws -> [String: Any] {
        let start = try XCTUnwrap(prompt.range(of: "```json"))
        let remainder = prompt[start.upperBound...]
        let end = try XCTUnwrap(remainder.range(of: "```"))
        let block = String(remainder[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(block.utf8)) as? [String: Any])
    }

    func testAgentPromptContextComesFromTheStoreNotTheWorkspaceCache() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let staleProfiles = model.profiles.map(\.id)
        let staleActive = model.activeProfileID
        _ = try store.createProfile(
            ProfileDraft(id: "team-live", name: "Team Live", kind: .team, members: ["alice"]),
            expectedRevision: store.snapshot().revision
        )
        _ = try store.use(profileID: "team-live", expectedRevision: store.snapshot().revision)

        XCTAssertEqual(model.profiles.map(\.id), staleProfiles, "the workspace keeps its cached list")
        XCTAssertEqual(model.activeProfileID, staleActive)
        let context = model.committedAgentPromptContext
        XCTAssertEqual(context.profiles.map(\.id), ["personal-default", "team-live"])
        XCTAssertEqual(context.activeProfileID, "team-live")
        let prompt = ProfileAgentPrompt.make(
            profiles: context.profiles,
            activeProfileID: context.activeProfileID,
            cli: .executable("/opt/homebrew/bin/ghpr")
        )
        let json = try promptContext(from: prompt)
        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default", "team-live"])
        let active = try XCTUnwrap(json["activeProfile"] as? [String: String])
        XCTAssertEqual(active, ["id": "team-live", "type": "team"])
    }

    func testAgentPromptContextIsEmptyWhenCommittedProfilesCannotBeRead() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertFalse(model.profiles.isEmpty)
        try Data("{ not json".utf8).write(to: store.fileURL)

        let context = model.committedAgentPromptContext
        XCTAssertTrue(context.profiles.isEmpty)
        XCTAssertEqual(context.activeProfileID, "")
        let prompt = ProfileAgentPrompt.make(
            profiles: context.profiles,
            activeProfileID: context.activeProfileID,
            cli: .executable("/opt/homebrew/bin/ghpr")
        )
        let json = try promptContext(from: prompt)
        XCTAssertTrue(json["activeProfile"] is NSNull)
        XCTAssertEqual(json["existingProfileIDs"] as? [String], [])
    }

    func testWorkspaceDuplicateSelectsTheCopyWithoutActivatingIt() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let original = try XCTUnwrap(model.selectedProfile)
        let revisionBefore = store.snapshot().revision
        var writes: [(UInt64, UInt64)] = []
        var adopted: [ProfilesDocument] = []
        model.onOwnWrite = { before, written in writes.append((before, written)) }
        model.adoptCommittedProfiles = { adopted.append($0) }

        XCTAssertTrue(model.duplicateSelectedProfile())

        let snapshot = store.snapshot()
        let duplicateID = try XCTUnwrap(model.selectedProfileID)
        let duplicate = try XCTUnwrap(snapshot.document.profile(id: duplicateID))
        XCTAssertNotEqual(duplicateID, original.id)
        XCTAssertEqual(snapshot.document.activeProfileID, original.id)
        XCTAssertEqual(model.activeProfileID, original.id)
        XCTAssertEqual(duplicate.views, original.views)
        XCTAssertEqual(duplicate.defaultBlockerRules, original.defaultBlockerRules)
        XCTAssertEqual(duplicate.inactiveBehavior, original.inactiveBehavior)
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.0, revisionBefore)
        XCTAssertEqual(writes.first?.1, snapshot.revision)
        XCTAssertEqual(adopted.last, snapshot.document)
    }

    func testWorkspaceDeletingActiveProfileAdoptsTheAtomicFallbackAndRefreshHook() throws {
        let store = store()
        let initial = store.snapshot()
        let duplicate = try store.duplicateProfile(id: "personal-default", expectedRevision: initial.revision)
        let active = try store.use(profileID: duplicate.duplicatedID, expectedRevision: duplicate.snapshot.revision)
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.selectProfile(duplicate.duplicatedID))
        var activatedDocuments: [ProfilesDocument] = []
        var adoptedDocuments: [ProfilesDocument] = []
        var writes: [(UInt64, UInt64)] = []
        model.activateDeletedProfile = { activatedDocuments.append($0) }
        model.adoptCommittedProfiles = { adoptedDocuments.append($0) }
        model.onOwnWrite = { before, written in writes.append((before, written)) }

        XCTAssertTrue(model.deleteProfile(
            id: duplicate.duplicatedID,
            expectedRevision: active.revision,
            confirmedActiveID: duplicate.duplicatedID
        ))

        let after = store.snapshot()
        XCTAssertNotEqual(after.revision, active.revision, "Deletion is the only follow-up write")
        XCTAssertNil(after.document.profile(id: duplicate.duplicatedID))
        XCTAssertEqual(after.document.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(model.selectedProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(model.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(activatedDocuments, [after.document])
        XCTAssertTrue(adoptedDocuments.isEmpty, "Active deletion goes through the activation hook")
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.0, active.revision)
        XCTAssertEqual(writes.first?.1, after.revision)
    }

    func testWorkspaceDeleteRefusalKeepsTheSelectedDraft() throws {
        let store = store()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.duplicateSelectedProfile())
        let selectedID = try XCTUnwrap(model.selectedProfileID)
        model.updateDraft { $0.basics.name = "Keep this draft" }
        let capturedRevision = try XCTUnwrap(model.draft?.baseRevision)
        let retainedDraft = model.draft
        let current = store.snapshot()
        _ = try store.duplicateProfile(id: ProfilesDocument.defaultProfileID, expectedRevision: current.revision)

        XCTAssertFalse(model.deleteProfile(
            id: selectedID,
            expectedRevision: capturedRevision,
            confirmedActiveID: model.activeProfileID
        ))

        XCTAssertEqual(model.selectedProfileID, selectedID)
        XCTAssertEqual(model.draft, retainedDraft)
        XCTAssertTrue(model.hasUnsavedWork)
        XCTAssertNotNil(store.snapshot().document.profile(id: selectedID))
    }

    func testWorkspaceDeletingInactiveProfileLeavesTheActivePointerAndRefreshAlone() throws {
        let store = store()
        let initial = store.snapshot()
        _ = try store.createProfile(
            ProfileDraft(id: "team", name: "Team", kind: .team, members: ["alice"]),
            expectedRevision: initial.revision
        )
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.selectProfile("team"))
        var activations: [ProfilesDocument] = []
        var adopted: [ProfilesDocument] = []
        model.activateDeletedProfile = { activations.append($0) }
        model.adoptCommittedProfiles = { adopted.append($0) }
        let activeBefore = model.activeProfileID

        XCTAssertTrue(model.deleteProfile(
            id: "team",
            expectedRevision: try XCTUnwrap(model.draft?.baseRevision),
            confirmedActiveID: activeBefore
        ))

        XCTAssertTrue(activations.isEmpty, "deleting an inactive profile does not change the active one")
        XCTAssertEqual(adopted, [store.snapshot().document])
        XCTAssertEqual(model.activeProfileID, activeBefore)
        XCTAssertEqual(model.selectedProfileID, activeBefore)
    }

    func testWorkspaceDeletingWithDanglingActivePointerRefreshesTheRepairedProfile() throws {
        let store = store()
        let dangling = ProfilesDocument(
            activeProfileID: ProfilesDocument.defaultProfileID,
            profiles: [
                Profile(id: ProfilesDocument.defaultProfileID, name: "Personal", kind: .personal),
                Profile(id: "team", name: "Team", kind: .team, teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]))
            ]
        )
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: ProfilesCodec.encode(dangling)) as? [String: Any]
        )
        object["activeProfileID"] = "removed-profile"
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: store.fileURL)
        let written = store.snapshot()
        let model = ProfilesSettingsWorkspaceModel(store: store)
        XCTAssertTrue(model.selectProfile("team"))
        var activated: [ProfilesDocument] = []
        model.activateDeletedProfile = { activated.append($0) }

        XCTAssertTrue(model.deleteProfile(
            id: "team",
            expectedRevision: written.revision,
            confirmedActiveID: "removed-profile"
        ))

        let committed = store.snapshot().document
        XCTAssertEqual(committed.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(activated, [committed], "the repaired active profile starts a fresh views round")
        XCTAssertEqual(model.selectedProfileID, ProfilesDocument.defaultProfileID)
    }

    // MARK: - Team roster sync in the consolidated workspace

    private func seedSyncableTeam(_ store: ProfileStore, id: String = "team") throws {
        let snapshot = store.snapshot()
        let created = try store.createProfile(
            ProfileDraft(id: id, name: "Team", kind: .team, members: ["alice"]),
            expectedRevision: snapshot.revision
        )
        var document = created.document
        document.activeProfileID = id
        guard let index = document.profiles.firstIndex(where: { $0.id == id }) else { return }
        var context = document.profiles[index].teamContext ?? TeamContext(memberSource: .githubTeam)
        context.memberSource = .githubTeam
        context.githubTeam = GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        document.profiles[index].teamContext = context
        _ = try store.applyProfiles(document, expectedRevision: created.revision)
    }

    private func recordingRefresher(
        store: ProfileStore,
        requests: @escaping (TeamRosterRequest) -> Void
    ) -> TeamRosterRefresher {
        { [now = self.now] request in
            requests(request)
            do {
                let recorded = try TeamMemberSync.record(
                    logins: ["alice", "bob"],
                    org: request.org,
                    slug: request.slug,
                    at: now,
                    store: store,
                    profileID: request.profileID,
                    expectedRevision: request.revision,
                    expectedActiveProfileID: request.profileID
                )
                switch recorded {
                case .written(let revision):
                    return .success(TeamRosterRefreshOutcome(memberCount: 2, revision: revision))
                case .unchanged:
                    return .success(TeamRosterRefreshOutcome(memberCount: 2, revision: nil))
                case .superseded:
                    return .failure(TeamRosterRefreshFailure("The team configuration changed while the read was out."))
                }
            } catch {
                return .failure(TeamRosterRefreshFailure(error.localizedDescription))
            }
        }
    }

    func testWorkspaceSyncPinsClickTimeTeamAndPreservesDraftWhenAdvancingBase() async throws {
        let store = store()
        try seedSyncableTeam(store)
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let revisionBefore = store.snapshot().revision
        model.updateDraft { draft in
            draft.basics.name = "Typed Name"
            draft.team?.context.members.append(TeamMemberEntry(login: "carol"))
        }
        let draftBefore = model.draft
        var requests: [TeamRosterRequest] = []
        var committed = 0
        model.rosterRefresher = recordingRefresher(store: store) { requests.append($0) }
        model.onRosterCommitted = { committed += 1 }

        await model.syncTeamRoster()

        XCTAssertEqual(requests, [
            TeamRosterRequest(profileID: "team", org: "SampleOrg", slug: "gateway", revision: revisionBefore)
        ])
        let draft = try XCTUnwrap(model.draft)
        XCTAssertEqual(draft.basics.name, "Typed Name", "sync must not replace typed edits")
        XCTAssertEqual(draft.team?.context.members.map(\.login), ["alice", "carol"])
        XCTAssertEqual(draft.team?.context.githubTeam?.logins, ["alice", "bob"])
        XCTAssertEqual(draft.baseRevision, store.snapshot().revision,
                       "the draft base follows the revision the sync wrote")
        XCTAssertEqual(
            model.profiles.first { $0.id == "team" }?.teamContext?.githubTeam?.logins,
            ["alice", "bob"]
        )
        XCTAssertTrue(model.hasUnsavedWork, "the typed edits stay unsaved after the roster sync")
        XCTAssertEqual(committed, 1, "a written sync asks the app to refresh Team Ops")
        XCTAssertEqual(model.message, "Synced 2 members.")
        XCTAssertNotEqual(draftBefore, model.draft)

        XCTAssertTrue(model.save())
        let saved = try XCTUnwrap(store.snapshot().document.profile(id: "team"))
        XCTAssertEqual(saved.name, "Typed Name")
        XCTAssertEqual(saved.teamContext?.members.map(\.login), ["alice", "carol"])
        XCTAssertEqual(saved.teamContext?.githubTeam?.logins, ["alice", "bob"])
    }

    func testWorkspaceSyncRefusalKeepsCurrentDraftAndDoesNotSignalRefresh() async throws {
        let store = store()
        try seedSyncableTeam(store)
        let model = ProfilesSettingsWorkspaceModel(store: store)
        let revisionBefore = store.snapshot().revision
        model.updateDraft { $0.basics.name = "Keep me" }
        let retainedDraft = model.draft
        var committed = 0
        model.rosterRefresher = { _ in .failure(TeamRosterRefreshFailure("GitHub refused the roster read.")) }
        model.onRosterCommitted = { committed += 1 }

        await model.syncTeamRoster()

        XCTAssertEqual(model.draft, retainedDraft)
        XCTAssertEqual(store.snapshot().revision, revisionBefore)
        XCTAssertEqual(model.message, "GitHub refused the roster read.")
        XCTAssertEqual(committed, 0)
    }

    func testWorkspaceSyncRequiresSavedOrgAndTeamBeforeAskingTheRefresher() async throws {
        let store = store()
        try seedSyncableTeam(store)
        let model = ProfilesSettingsWorkspaceModel(store: store)
        model.updateDraft { draft in
            draft.team?.context.githubTeam?.slug = "other-team"
        }
        let retainedDraft = model.draft
        var calls = 0
        model.rosterRefresher = { _ in
            calls += 1
            return .failure(TeamRosterRefreshFailure("unexpected"))
        }

        await model.syncTeamRoster()

        XCTAssertEqual(calls, 0)
        XCTAssertEqual(model.draft, retainedDraft)
        XCTAssertEqual(
            model.message,
            "Save these team settings first: Sync now reads the roster for the team as it is saved."
        )
    }

    func testWorkspaceSwitchingProfileDuringSyncDropsTheLateAnswerAndKeepsTheNewDraft() async throws {
        let store = store()
        try seedSyncableTeam(store)
        let model = ProfilesSettingsWorkspaceModel(store: store)
        var capturedRequest: TeamRosterRequest?
        var continuation: CheckedContinuation<Result<TeamRosterRefreshOutcome, TeamRosterRefreshFailure>, Never>?
        model.rosterRefresher = { request in
            capturedRequest = request
            return await withCheckedContinuation { continuation = $0 }
        }
        var committed = 0
        model.onRosterCommitted = { committed += 1 }

        let task = Task { await model.syncTeamRoster() }
        while continuation == nil { await Task.yield() }
        XCTAssertTrue(model.isRefreshingRoster)
        XCTAssertTrue(model.selectProfile(ProfilesDocument.defaultProfileID))
        model.updateDraft { $0.basics.name = "Personal typed" }
        let personalDraft = model.draft
        let request = try XCTUnwrap(capturedRequest)
        let recorded = try TeamMemberSync.record(
            logins: ["alice", "bob"],
            org: request.org,
            slug: request.slug,
            at: now,
            store: store,
            profileID: request.profileID,
            expectedRevision: request.revision,
            expectedActiveProfileID: request.profileID
        )
        guard case .written(let writtenRevision) = recorded else {
            return XCTFail("The delayed sync fixture must write the roster")
        }
        continuation?.resume(returning: .success(TeamRosterRefreshOutcome(memberCount: 2, revision: writtenRevision)))
        continuation = nil
        await task.value

        XCTAssertEqual(model.selectedProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(model.draft, personalDraft, "the other profile's draft is untouched")
        XCTAssertEqual(committed, 1, "the committed roster refreshes Team Ops even after the selected row changes")
        XCTAssertEqual(
            store.snapshot().document.profile(id: "team")?.teamContext?.githubTeam?.logins,
            ["alice", "bob"],
            "the write belongs to the request even though its UI answer is stale"
        )
        XCTAssertFalse(model.isRefreshingRoster)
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

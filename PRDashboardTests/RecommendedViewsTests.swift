import XCTest
@testable import PRDashboard

@MainActor
final class RecommendedViewsTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("recommended-views-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private let personalSlots: [PinnedSlots.Occupant] = [
        .fixed(PinnedSlots.allID),
        .view(BuiltinViews.authoredID),
        .view(BuiltinViews.reviewRequestedID),
        .view(BuiltinViews.milestonesID)
    ]

    private let teamSlots: [PinnedSlots.Occupant] = [
        .fixed(PinnedSlots.allID),
        .view(BuiltinViews.milestonesID),
        .view(BuiltinViews.unassignedID),
        .view(BuiltinViews.blockedID)
    ]

    private func custom(id: String, name: String = "Custom", pinned: Bool = false) -> SavedViewDefinition {
        var view = SavedViewDefinition(
            id: id,
            name: name,
            kind: .search,
            scope: .personal,
            source: SavedViewSource(query: "is:pr is:open org:SampleOrg label:bug"),
            display: ViewDisplay(pinned: pinned)
        )
        view.notifications = ViewNotificationSettings(mode: .digest, triggers: [.ciFailed])
        return view
    }

    // MARK: - Pure draft transformation

    func testPersonalPresetPinsMyPRsReviewsAndMilestonesInSlotOrder() {
        let draft = RecommendedViews.applying(
            to: BuiltinViews.normalized([]),
            preset: .personal
        )

        XCTAssertEqual(PinnedSlotsAdapter.slots(from: draft).occupants, personalSlots)
        XCTAssertTrue(draft.contains { $0.id == BuiltinViews.mentionsID }, "common built-ins stay in the list")
    }

    func testTeamPresetPinsMilestonesUnassignedAndBlockedInSlotOrder() {
        let draft = RecommendedViews.applying(
            to: BuiltinViews.normalized([]),
            preset: .team
        )

        XCTAssertEqual(PinnedSlotsAdapter.slots(from: draft).occupants, teamSlots)
        XCTAssertFalse(draft.first { $0.id == BuiltinViews.authoredID }?.display.pinned ?? true)
    }

    func testTeamPresetAppliesTheTeamProfilesDefaultSLA() {
        let rules = BlockerRules(
            staleHours: 72,
            unassignedReviewHours: 36,
            treatDraftAsBlocked: false,
            excludeWeekendsForStaleness: true,
            ignoreBotOnlyThreads: true,
            treatOptionalCIFailureAsBlocked: false,
            allowReadyWithoutReview: false
        )
        let draft = RecommendedViews.applying(
            to: BuiltinViews.normalized([]),
            preset: .team,
            defaults: rules
        )

        let unassigned = draft.first { $0.id == BuiltinViews.unassignedID }
        let blocked = draft.first { $0.id == BuiltinViews.blockedID }
        XCTAssertEqual(unassigned?.blockerRules.staleHours, 72)
        XCTAssertEqual(unassigned?.blockerRules.unassignedReviewHours, 36)
        XCTAssertEqual(blocked?.blockerRules.staleHours, 72)
        XCTAssertEqual(blocked?.blockerRules.unassignedReviewHours, 36)
    }

    func testPersonalPresetLeavesBuiltinRulesAlone() {
        let draft = RecommendedViews.applying(
            to: BuiltinViews.normalized([]),
            preset: .personal,
            defaults: BlockerRules(staleHours: 72, unassignedReviewHours: 36)
        )
        let authored = draft.first { $0.id == BuiltinViews.authoredID }
        XCTAssertEqual(authored?.blockerRules.staleHours, 48, "the personal preset does not rewrite SLA fields")
    }

    func testCustomViewsAndTheirContentArePreserved() {
        let mine = custom(id: "my-triage", name: "My Triage", pinned: true)
        let second = custom(id: "my-watch", name: "My Watch")
        let draft = RecommendedViews.applying(
            to: BuiltinViews.normalized([]) + [mine, second],
            preset: .personal
        )

        let kept = draft.first { $0.id == "my-triage" }
        XCTAssertEqual(kept?.name, "My Triage")
        XCTAssertEqual(kept?.source.query, mine.source.query)
        XCTAssertEqual(kept?.notifications, mine.notifications)
        XCTAssertFalse(kept?.display.pinned ?? true, "it leaves the bar to make room but is not deleted")
        XCTAssertEqual(draft.first { $0.id == "my-watch" }, second, "an unpinned custom view is untouched")
        XCTAssertEqual(draft.count, BuiltinViews.normalized([]).count + 2)
    }

    func testApplyingTwiceIsIdempotentAndNeverDuplicatesViews() {
        let initial = BuiltinViews.normalized([]) + [custom(id: "my-triage")]
        let once = RecommendedViews.applying(to: initial, preset: .team)
        let twice = RecommendedViews.applying(to: once, preset: .team)

        XCTAssertEqual(once, twice)
        XCTAssertEqual(once.map(\.id).count, Set(once.map(\.id)).count)
        XCTAssertEqual(once.filter { $0.id == "my-triage" }.count, 1)
    }

    func testPresetRestoresTheRegisteredMilestonesViewToAnOlderCatalog() {
        let olderViews = BuiltinViews.definitions.filter { $0.id != BuiltinViews.milestonesID }
        let draft = RecommendedViews.applying(to: olderViews, preset: .personal)

        XCTAssertEqual(draft.filter { $0.id == BuiltinViews.milestonesID }.count, 1)
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.milestonesID }?.kind, .builtin)
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: draft).occupants, personalSlots)
    }

    // MARK: - Settings → Views draft, preview, save, cancel, receipts

    private func profileStore() -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    private func seed(_ store: ProfileStore, kind: ProfileKind = .team, rules: BlockerRules = BlockerRules()) throws -> Profile {
        let profile = Profile(
            id: "team-sampleorg",
            name: "SampleOrg",
            kind: kind,
            views: BuiltinViews.normalized([]) + [custom(id: "my-triage", name: "My Triage")],
            defaultBlockerRules: rules,
            teamContext: kind == .team
                ? TeamContext(memberSource: .hybrid, members: [TeamMemberEntry(login: "ann")], githubTeam: GitHubTeamCache(org: "sampleorg", slug: "gateway"))
                : nil
        )
        try store.applyProfiles(
            ProfilesDocument(activeProfileID: profile.id, profiles: [profile]),
            expectedRevision: store.snapshot().revision
        )
        return profile
    }

    func testViewsPresetChangesOnlyTheDraftUntilSaveAndKeepsTheReceipt() throws {
        let store = profileStore()
        let rules = BlockerRules(staleHours: 60, unassignedReviewHours: 30)
        _ = try seed(store, rules: rules)
        let revisionBefore = store.snapshot().revision
        let viewsStore = ProfileViewsStore(store: store, profileID: { "team-sampleorg" })
        let model = SettingsViewsModel(store: viewsStore)

        let originalSaved = model.saved
        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertNotEqual(model.draft, originalSaved, "the preview reads the changed draft")
        XCTAssertEqual(model.saved, originalSaved, "nothing is committed yet")
        XCTAssertEqual(viewsStore.load().document.views, originalSaved, "the file is untouched before Save")
        XCTAssertEqual(model.recommendedViewsPresetForTesting, .team)

        var receipt: (UInt64, UInt64)?
        model.onOwnWrite = { before, written in receipt = (before, written) }
        model.save()

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(receipt?.0, revisionBefore)
        let revisionAfter = store.snapshot().revision
        XCTAssertNotEqual(revisionAfter, revisionBefore)
        XCTAssertEqual(receipt?.1, revisionAfter)
        let committed = viewsStore.load().document.views
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: committed).occupants, teamSlots)
        XCTAssertEqual(committed.first { $0.id == BuiltinViews.unassignedID }?.blockerRules.unassignedReviewHours, 30)
        XCTAssertEqual(committed.first { $0.id == BuiltinViews.blockedID }?.blockerRules.staleHours, 60)
        XCTAssertTrue(committed.contains { $0.id == "my-triage" }, "custom views survive the save")
    }

    func testCancelAfterPresetLeavesTheFileAndDraftAsSaved() throws {
        let store = profileStore()
        _ = try seed(store)
        let revisionBefore = store.snapshot().revision
        let viewsStore = ProfileViewsStore(store: store, profileID: { "team-sampleorg" })
        let model = SettingsViewsModel(store: viewsStore)
        let saved = model.saved

        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertTrue(model.hasChanges)
        model.cancel()

        XCTAssertEqual(model.draft, saved)
        XCTAssertFalse(model.hasChanges)
        XCTAssertEqual(viewsStore.load().document.views, saved)
        XCTAssertEqual(store.snapshot().revision, revisionBefore, "cancel never writes")
    }

    func testStaleDraftStillRefusesAfterARemoteWriteAndKeepsThePresetDraft() throws {
        let store = profileStore()
        _ = try seed(store)
        let viewsStore = ProfileViewsStore(store: store, profileID: { "team-sampleorg" })
        let model = SettingsViewsModel(store: viewsStore)
        XCTAssertTrue(model.applyRecommendedViews())

        var document = store.snapshot().document
        document.profiles[0].views.append(custom(id: "remote-view", name: "Remote"))
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        model.save()

        XCTAssertNotNil(model.errorMessage, "a write this window never saw is still refused")
        XCTAssertTrue(model.hasChanges, "the preset draft stays on screen")
        XCTAssertTrue(viewsStore.load().document.views.contains { $0.id == "remote-view" }, "the external edit survived")
    }

    func testPresetOnAPersonalProfileUsesThePersonalOrderAndIgnoresTeamRules() throws {
        let store = profileStore()
        _ = try seed(store, kind: .personal, rules: BlockerRules(staleHours: 99, unassignedReviewHours: 88))
        var document = store.snapshot().document
        document.profiles[0].views = document.profiles[0].views.map { view in
            var unpinned = view
            unpinned.display.pinned = false
            return unpinned
        }
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        let viewsStore = ProfileViewsStore(store: store, profileID: { "team-sampleorg" })
        let model = SettingsViewsModel(store: viewsStore)

        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertEqual(model.draftSlots.occupants, personalSlots)
        XCTAssertEqual(
            model.draft.first { $0.id == BuiltinViews.authoredID }?.blockerRules.staleHours,
            BuiltinViews.definitions.first { $0.id == BuiltinViews.authoredID }?.blockerRules.staleHours
        )

        model.save()

        XCTAssertNil(model.errorMessage)
        let saved = viewsStore.load().document.views
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: saved).occupants, personalSlots)
    }

    func testReadOnlyViewsDraftRefusesRecommendedPreset() throws {
        let store = profileStore()
        _ = try seed(store)
        var document = store.snapshot().document
        document.schemaVersion = ProfilesDocument.currentVersion + 1
        try ProfilesCodec.encode(document).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))
        let model = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))

        XCTAssertTrue(model.isReadOnly)
        XCTAssertFalse(model.applyRecommendedViews())
    }

    func testProfileSettingsRoutingCapturesTheActiveProfileAndSection() throws {
        let personal = Profile(id: "personal", name: "Personal", kind: .personal)
        let team = Profile(id: "team", name: "Team", kind: .team)
        let document = ProfilesDocument(activeProfileID: team.id, profiles: [personal, team])

        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.manageProfiles, in: document),
            ProfileSettingsRoute(
                intent: .manageProfiles,
                profileID: "team",
                section: .basicAndTeam,
                recommendedPreset: nil
            )
        )
        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.manageProfiles, in: document).legacyTab,
            .profiles
        )
        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.editTeam, in: document).legacyTab,
            .team
        )
        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.editViews, in: document),
            ProfileSettingsRoute(
                intent: .editViews,
                profileID: "team",
                section: .viewsAndMenuBar,
                recommendedPreset: nil
            )
        )
        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.editViews, in: document).legacyTab,
            .views
        )
        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.applyRecommendedViews, in: document),
            ProfileSettingsRoute(
                intent: .applyRecommendedViews,
                profileID: "team",
                section: .viewsAndMenuBar,
                recommendedPreset: .team
            )
        )
        XCTAssertEqual(
            ProfileSettingsRouting.resolve(.applyRecommendedViews, in: document).legacyTab,
            .views
        )

        let dangling = ProfilesDocument(activeProfileID: "deleted", profiles: [personal, team])
        let decodedDangling = try ProfilesCodec.decode(ProfilesCodec.encode(dangling))
        let manageRoute = ProfileSettingsRouting.resolve(.manageProfiles, in: decodedDangling)
        XCTAssertNil(manageRoute.profileID)
        XCTAssertEqual(
            ProfileSettingsRouteGuard.target(of: manageRoute, profileExists: { _ in true }),
            .manageProfilesWithoutTarget
        )

        for intent in [ProfileSettingsIntent.editTeam, .editViews, .applyRecommendedViews] {
            let route = ProfileSettingsRouting.resolve(intent, in: decodedDangling)
            XCTAssertNil(route.profileID)
            XCTAssertEqual(
                ProfileSettingsRouteGuard.target(of: route, profileExists: { _ in true }),
                .targetUnavailable,
                "\(intent) must not fall back to the first decodable profile"
            )
        }
        XCTAssertEqual(
            ProfileSettingsRouting.targetUnavailableMessage,
            "The active profile named in profiles.json no longer exists, so that profile section could not be opened. Open Manage Profiles to choose an active profile."
        )
        XCTAssertEqual(
            ProfileSettingsRouting.unavailableMessage(
                for: ProfileSettingsRouting.resolve(.editViews, in: decodedDangling)
            ),
            ProfileSettingsRouting.targetUnavailableMessage
        )
        let deletedAfterClick = ProfileSettingsRoute(
            intent: .editViews,
            profileID: "team",
            section: .viewsAndMenuBar,
            recommendedPreset: nil
        )
        XCTAssertEqual(
            ProfileSettingsRouting.unavailableMessage(for: deletedAfterClick),
            ProfileSettingsRouting.requestedProfileUnavailableMessage,
            "a target deleted after the click must not claim the active id is dangling"
        )
    }

    func testAllProfileSettingsEntrypointsLandInTheConsolidatedWorkspace() {
        let profile = Profile(id: "team", name: "Team", kind: .team)
        let document = ProfilesDocument(activeProfileID: profile.id, profiles: [profile])
        let expected: [(ProfileSettingsIntent, ProfileSettingsSection)] = [
            (.manageProfiles, .basicAndTeam),
            (.editTeam, .basicAndTeam),
            (.editViews, .viewsAndMenuBar),
            (.applyRecommendedViews, .viewsAndMenuBar)
        ]

        for (intent, section) in expected {
            let route = ProfileSettingsRouting.resolve(intent, in: document)
            XCTAssertEqual(route.settingsTab, .profiles, "\(intent) opens the consolidated Profiles page")
            XCTAssertEqual(route.workspaceSection, section, "\(intent) lands on its final section")
            XCTAssertEqual(route.profileID, profile.id, "\(intent) keeps the click-time profile")
        }
    }

    func testProfileSettingsRouteGuardGroupsOldWorkspaceDraftsAndRefusesMixedDrafts() {
        XCTAssertEqual(
            ProfileSettingsRouteGuard.decision(
                profileFormIsDirty: true,
                viewsAreDirty: false,
                teamIsDirty: false
            ),
            .confirm(.profileForm)
        )
        XCTAssertEqual(
            ProfileSettingsRouteGuard.decision(
                profileFormIsDirty: false,
                viewsAreDirty: true,
                teamIsDirty: true
            ),
            .confirm(.workspacePages),
            "Views and Team share the existing window transaction"
        )
        XCTAssertEqual(
            ProfileSettingsRouteGuard.decision(
                profileFormIsDirty: true,
                viewsAreDirty: true,
                teamIsDirty: false
            ),
            .multipleDrafts
        )
        XCTAssertEqual(
            ProfileSettingsRouteGuard.decision(
                profileFormIsDirty: false,
                viewsAreDirty: false,
                teamIsDirty: false
            ),
            .proceed
        )
    }

    @MainActor
    func testDirtyProfileFormSaveAndDiscardCanFinishCapturedRouteWithoutSwitchingProfiles() {
        let route = ProfileSettingsRoute(
            intent: .editViews,
            profileID: "team",
            section: .viewsAndMenuBar,
            recommendedPreset: nil
        )
        let navigation = SettingsNavigation()
        var formIsDirty = true
        var saveCount = 0
        var discardCount = 0
        navigation.profileExists = { $0 == "team" }
        navigation.activeProfileID = { "team" }
        navigation.hasUnsavedProfileWork = { formIsDirty }
        navigation.saveProfileWork = {
            saveCount += 1
            formIsDirty = false
            return true
        }
        navigation.discardProfileWork = {
            discardCount += 1
            formIsDirty = false
        }

        let saveRequest = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            ProfileSettingsRouteGuard.decision(
                profileFormIsDirty: navigation.hasUnsavedProfileWork(),
                viewsAreDirty: false,
                teamIsDirty: false
            ),
            .confirm(.profileForm)
        )
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(saveRequest, owner: .profileForm, answer: .save),
            .proceed
        )
        XCTAssertFalse(formIsDirty)
        XCTAssertEqual(saveCount, 1)
        XCTAssertEqual(discardCount, 0)
        XCTAssertEqual(navigation.activeProfileID(), "team")
        navigation.consumeProfileSettingsRoute(saveRequest)
        XCTAssertNil(navigation.pendingProfileSettingsRoute, "reopening cannot replay the completed route")

        formIsDirty = true
        let discardRequest = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(discardRequest, owner: .profileForm, answer: .discard),
            .proceed
        )
        XCTAssertFalse(formIsDirty)
        XCTAssertEqual(saveCount, 1)
        XCTAssertEqual(discardCount, 1)
        XCTAssertEqual(navigation.activeProfileID(), "team")
    }

    @MainActor
    func testCancelledOrRefusedRecommendedRouteEndsWithoutChangingDraftOrReplaying() throws {
        let route = ProfileSettingsRoute(
            intent: .applyRecommendedViews,
            profileID: "team-sampleorg",
            section: .viewsAndMenuBar,
            recommendedPreset: .team
        )
        let store = profileStore()
        _ = try seed(store)
        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let savedDraft = views.draft
        let navigation = SettingsNavigation()
        let formIsDirty = true
        var saveCount = 0
        navigation.profileExists = { $0 == "team-sampleorg" }
        navigation.activeProfileID = { "team-sampleorg" }
        navigation.hasUnsavedProfileWork = { formIsDirty }
        navigation.saveProfileWork = {
            saveCount += 1
            return false
        }

        let cancelled = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(cancelled, owner: .profileForm, answer: .cancel),
            .cancelled
        )
        XCTAssertTrue(formIsDirty)
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertEqual(saveCount, 0)
        XCTAssertNil(navigation.pendingRecommendedViewsApply)

        let refused = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(refused, owner: .profileForm, answer: .save),
            .saveFailed(.profiles)
        )
        XCTAssertTrue(formIsDirty, "a rejected write leaves the form input in place")
        XCTAssertNil(navigation.pendingProfileSettingsRoute, "a rejected attempt cannot replay on reopen")
        XCTAssertNil(navigation.pendingRecommendedViewsApply)
        XCTAssertEqual(saveCount, 1)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(refused, owner: .profileForm, answer: .save),
            .superseded
        )

        let reopened = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: reopened), .noRequest)
        XCTAssertEqual(reopened.draft, savedDraft)
    }

    @MainActor
    func testProfileSettingsRouteDoesNotSaveWhenTargetDisappearsOrRequestIsSuperseded() throws {
        let store = profileStore()
        _ = try seed(store)
        let route = ProfileSettingsRoute(
            intent: .applyRecommendedViews,
            profileID: "team-sampleorg",
            section: .viewsAndMenuBar,
            recommendedPreset: .team
        )
        let views = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let savedDraft = views.draft
        let navigation = SettingsNavigation()
        var targetExists = true
        var saveCount = 0
        navigation.profileExists = { $0 == "team-sampleorg" && targetExists }
        navigation.activeProfileID = { "team-sampleorg" }
        navigation.saveProfileWork = {
            saveCount += 1
            return true
        }

        let deleted = navigation.requestProfileSettingsRoute(route)
        targetExists = false
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(deleted, owner: .profileForm, answer: .save),
            .profileUnavailable
        )
        XCTAssertEqual(saveCount, 0)
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingRecommendedViewsApply)

        targetExists = true
        let stale = navigation.requestProfileSettingsRoute(route)
        let current = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(stale, owner: .profileForm, answer: .discard),
            .superseded
        )
        XCTAssertEqual(navigation.pendingProfileSettingsRoute, current)
        XCTAssertEqual(saveCount, 0)
        targetExists = false
        let deletedAgain = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(deletedAgain, owner: .profileForm, answer: .discard),
            .profileUnavailable
        )
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingRecommendedViewsApply)
        let reopened = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: reopened), .noRequest)
        XCTAssertEqual(reopened.draft, savedDraft)
    }

    func testProfileSettingsRouteCancellationOnlyClearsItsOwnSerial() {
        let route = ProfileSettingsRoute(
            intent: .editViews,
            profileID: "team-sampleorg",
            section: .viewsAndMenuBar,
            recommendedPreset: nil
        )
        let navigation = SettingsNavigation()
        let first = navigation.requestProfileSettingsRoute(route)
        let second = navigation.requestProfileSettingsRoute(route)

        navigation.cancelProfileSettingsRoute(first)
        XCTAssertEqual(navigation.pendingProfileSettingsRoute, second)
        navigation.cancelProfileSettingsRoute(second)
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
    }

    @MainActor
    func testManageProfilesWithoutTargetStillSavesOrDiscardsADirtyDraftBeforeLanding() {
        let navigation = SettingsNavigation()
        navigation.profileExists = { _ in false }
        var saves = 0
        navigation.saveProfileWork = {
            saves += 1
            return true
        }
        let route = ProfileSettingsRoute(
            intent: .manageProfiles,
            profileID: nil,
            section: .basicAndTeam,
            recommendedPreset: nil
        )
        let request = navigation.requestProfileSettingsRoute(route)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(request, owner: .profileForm, answer: .save),
            .proceed,
            "Manage Profiles may still reach its page after saving the open draft"
        )
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(navigation.pendingProfileSettingsRoute, request)

        let specific = ProfileSettingsRoute(
            intent: .applyRecommendedViews,
            profileID: "team",
            section: .viewsAndMenuBar,
            recommendedPreset: .team
        )
        let deleted = navigation.requestProfileSettingsRoute(specific)
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(deleted, owner: .profileForm, answer: .discard),
            .profileUnavailable
        )
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingRecommendedViewsApply, "an unavailable target never queues a replay")
    }

    @MainActor
    func testRecommendedViewsApplyActivatesOnlyOnceAndDoesNotReplayOnReopen() throws {
        let store = profileStore()
        _ = try seed(store)
        let model = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let navigation = SettingsNavigation()
        navigation.requestApplyRecommendedViews(profileID: "team-sampleorg")
        XCTAssertEqual(navigation.pendingRecommendedViewsApply?.profileID, "team-sampleorg")

        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: model),
                       .applied(profileID: "team-sampleorg"))
        XCTAssertEqual(model.draftSlots.occupants, teamSlots)
        XCTAssertNil(navigation.pendingRecommendedViewsApply, "the request is one-shot")

        // Closing and reopening Settings builds a fresh model over the same navigation; the
        // already-applied request must not run a second time on it.
        let reopened = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let untouched = reopened.draft
        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: reopened), .noRequest)
        XCTAssertEqual(reopened.draft, untouched)
    }

    @MainActor
    func testRecommendedViewsApplyLeavesAnotherProfilesDraftAloneUntilTheRequestedProfileOpens() throws {
        let store = profileStore()
        _ = try seed(store)
        var document = store.snapshot().document
        var other = document.profiles[0]
        other.id = "team-other"
        other.name = "Other Team"
        document.profiles.append(other)
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        // Settings was opened on the first team profile, and it already holds an edit.
        let pinnedA = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        XCTAssertEqual(pinnedA.editingProfileID, "team-sampleorg")
        XCTAssertTrue(pinnedA.applyRecommendedViews())
        let editedDraft = pinnedA.draft

        let navigation = SettingsNavigation()
        navigation.requestApplyRecommendedViews(profileID: "team-other")
        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: pinnedA),
                       .profileMismatch(editingProfileID: "team-sampleorg"))
        XCTAssertEqual(pinnedA.draft, editedDraft, "the other profile's draft is left exactly as it was")
        XCTAssertEqual(pinnedA.errorMessage, RecommendedViewsApplyHandler.mismatchMessage)
        XCTAssertNil(navigation.pendingRecommendedViewsApply,
                     "a mismatched old window ends the request instead of replaying it later")

        // Reopening Settings cannot replay an attempt that was already ended.
        let pinnedB = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-other" }))
        let originalDraft = pinnedB.draft
        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: pinnedB), .noRequest)
        XCTAssertEqual(pinnedB.draft, originalDraft)
    }

    @MainActor
    func testDeletedRecommendedViewsTargetEndsWithoutReplay() throws {
        let store = profileStore()
        _ = try seed(store)
        let model = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let navigation = SettingsNavigation()
        navigation.profileExists = { _ in false }
        navigation.requestApplyRecommendedViews(profileID: "team-sampleorg", preset: .team)

        XCTAssertEqual(
            RecommendedViewsApplyHandler.handle(navigation, model: model),
            .profileRemoved(profileID: "team-sampleorg")
        )
        XCTAssertNil(navigation.pendingRecommendedViewsApply)
        let reopened = SettingsViewsModel(store: ProfileViewsStore(store: store, profileID: { "team-sampleorg" }))
        let originalDraft = reopened.draft
        XCTAssertEqual(RecommendedViewsApplyHandler.handle(navigation, model: reopened), .noRequest)
        XCTAssertEqual(reopened.draft, originalDraft)
    }

    // MARK: - New Profile form

    private func profileSettings() -> ProfileSettingsModel {
        ProfileSettingsModel(store: profileStore())
    }

    func testNewPersonalProfileFormAppliesRecommendedViewsAndPersistsOnlyOnSave() throws {
        let store = profileStore()
        _ = try seed(store, kind: .personal)
        let model = ProfileSettingsModel(store: store)
        model.reload()
        model.beginCreate()
        model.updateForm {
            $0.id = "work"
            $0.name = "Work"
            $0.kind = .personal
        }
        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: model.formPreviewViews).occupants, personalSlots)

        let onDiskBefore = store.snapshot().document
        XCTAssertNil(onDiskBefore.profile(id: "work"), "the profile is still only a draft")
        XCTAssertEqual(model.form?.views != nil, true)

        model.saveForm()
        XCTAssertNil(model.form)
        let created = try XCTUnwrap(store.snapshot().document.profile(id: "work"))
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: created.views).occupants, personalSlots)
        XCTAssertEqual(created.kind, .personal)
    }

    func testNewTeamProfileFormUsesTeamOrderAndKeepsCustomViewsFromTheDraft() throws {
        let store = profileStore()
        _ = try seed(store, kind: .personal)
        let model = ProfileSettingsModel(store: store)
        model.reload()
        model.beginCreate()
        model.updateForm {
            $0.id = "gateway"
            $0.name = "Gateway"
            $0.kind = .team
            $0.members = "ann"
        }

        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: model.formPreviewViews).occupants, teamSlots)
        XCTAssertTrue(model.applyRecommendedViews() == false, "a second apply changes nothing")

        model.saveForm()
        let created = try XCTUnwrap(store.snapshot().document.profile(id: "gateway"))
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: created.views).occupants, teamSlots)
        XCTAssertEqual(created.teamContext?.members.map(\.login), ["ann"])
    }

    func testNewProfileFormCancelDropsPresetAndWritesNothing() throws {
        let store = profileStore()
        _ = try seed(store, kind: .personal)
        let revisionBefore = store.snapshot().revision
        let model = ProfileSettingsModel(store: store)
        model.reload()
        model.beginCreate()
        model.updateForm {
            $0.id = "work"
            $0.name = "Work"
        }
        XCTAssertTrue(model.applyRecommendedViews())
        model.cancelForm()

        XCTAssertNil(model.form)
        XCTAssertNil(store.snapshot().document.profile(id: "work"))
        XCTAssertEqual(store.snapshot().revision, revisionBefore)
    }

    func testNewProfileFormKindSwitchReappliesThePresetForTheNewKind() throws {
        let store = profileStore()
        _ = try seed(store, kind: .personal)
        let model = ProfileSettingsModel(store: store)
        model.reload()
        model.beginCreate()
        model.updateForm {
            $0.id = "work"
            $0.name = "Work"
            $0.kind = .personal
        }
        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: model.formPreviewViews).occupants, personalSlots)

        model.updateForm {
            $0.kind = .team
            $0.members = "ann"
        }
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: model.formPreviewViews).occupants, teamSlots)

        model.updateForm { $0.kind = .personal }
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: model.formPreviewViews).occupants, personalSlots)
        XCTAssertNil(model.formPreviewViews.first { $0.id == BuiltinViews.unassignedID }?.teamScope)
        let canonicalUnassigned = BuiltinViews.definitions.first { $0.id == BuiltinViews.unassignedID }
        let canonicalBlocked = BuiltinViews.definitions.first { $0.id == BuiltinViews.blockedID }
        XCTAssertEqual(
            model.formPreviewViews.first { $0.id == BuiltinViews.unassignedID }?.blockerRules,
            canonicalUnassigned?.blockerRules,
            "Team → Personal undoes the team SLA on Unassigned"
        )
        XCTAssertEqual(
            model.formPreviewViews.first { $0.id == BuiltinViews.blockedID }?.blockerRules,
            canonicalBlocked?.blockerRules,
            "Team → Personal undoes the team SLA on Blocked"
        )
    }

    func testExternalWriteStillRefusesTheNewProfileFormAfterPreset() throws {
        let store = profileStore()
        _ = try seed(store, kind: .personal)
        let model = ProfileSettingsModel(store: store)
        model.reload()
        model.beginCreate()
        model.updateForm {
            $0.id = "work"
            $0.name = "Work"
        }
        XCTAssertTrue(model.applyRecommendedViews())

        var document = store.snapshot().document
        document.profiles.append(Profile(id: "other", name: "Other", kind: .personal))
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        model.saveForm()

        XCTAssertNotNil(model.form, "the form stays open")
        XCTAssertEqual(model.form?.views != nil, true, "the preset views stay in the draft")
        XCTAssertNotNil(model.message)
        XCTAssertNil(store.snapshot().document.profile(id: "work"), "the external edit is not overwritten")
    }

    // MARK: - Team scope metadata, normalization and packages

    func testTeamPresetRecordsScopeOnlyOnTheTwoTeamBuiltins() {
        let scope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        let draft = RecommendedViews.applying(
            to: BuiltinViews.normalized([]),
            preset: .team,
            teamScope: scope
        )
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.unassignedID }?.teamScope, scope)
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.blockedID }?.teamScope, scope)
        for id in [BuiltinViews.authoredID, BuiltinViews.readyID, BuiltinViews.mentionsID] {
            XCTAssertNil(draft.first { $0.id == id }?.teamScope, "\(id) is not narrowed")
        }
        let customView = custom(id: "mine")
        let withCustom = RecommendedViews.applying(
            to: BuiltinViews.normalized([]) + [customView],
            preset: .team,
            teamScope: scope
        )
        XCTAssertNil(withCustom.first { $0.id == "mine" }?.teamScope)
    }

    func testTeamPresetWithoutConfiguredOrgClearsAnyPreviousScope() {
        let scoped = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        let first = RecommendedViews.applying(
            to: BuiltinViews.normalized([]),
            preset: .team,
            teamScope: scoped
        )
        let second = RecommendedViews.applying(
            to: first,
            preset: .team,
            teamScope: nil
        )
        XCTAssertNil(second.first { $0.id == BuiltinViews.unassignedID }?.teamScope)
        XCTAssertNil(second.first { $0.id == BuiltinViews.blockedID }?.teamScope)
    }

    func testPresetRestoresVisibilityOnlyForItsOwnRecommendedItems() {
        var views = BuiltinViews.normalized([])
        let hiddenIDs = [
            BuiltinViews.authoredID,
            BuiltinViews.reviewRequestedID,
            BuiltinViews.milestonesID,
            BuiltinViews.blockedID
        ]
        for index in views.indices where hiddenIDs.contains(views[index].id) {
            views[index].isHidden = true
        }
        var hiddenCustom = custom(id: "mine")
        hiddenCustom.isHidden = true
        views.append(hiddenCustom)

        let draft = RecommendedViews.applying(to: views, preset: .personal)
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.authoredID }?.isHidden, false)
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.reviewRequestedID }?.isHidden, false)
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.milestonesID }?.isHidden, false)
        XCTAssertEqual(draft.first { $0.id == BuiltinViews.blockedID }?.isHidden, true,
                       "a view outside this preset keeps its visibility")
        XCTAssertEqual(draft.first { $0.id == "mine" }?.isHidden, true)
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: draft).occupants, personalSlots)
    }

    func testPresetUnhidesHiddenRecommendedBuiltinInPreviewDraftAndSavedCatalog() throws {
        let store = profileStore()
        _ = try seed(store)
        var document = store.snapshot().document
        for index in document.profiles[0].views.indices {
            if document.profiles[0].views[index].id == BuiltinViews.blockedID
                || document.profiles[0].views[index].id == "my-triage" {
                document.profiles[0].views[index].isHidden = true
            }
        }
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        let viewsStore = ProfileViewsStore(store: store, profileID: { "team-sampleorg" })
        let model = SettingsViewsModel(store: viewsStore)

        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertEqual(model.draftSlots.occupants, teamSlots,
                       "the 400pt preview reads every pinned recommended slot")
        model.save()

        let saved = viewsStore.load().document.views
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: saved).occupants, teamSlots)
        XCTAssertEqual(saved.first { $0.id == BuiltinViews.blockedID }?.isHidden, false)
        XCTAssertEqual(saved.first { $0.id == "my-triage" }?.isHidden, true)
    }

    func testOldCatalogWithoutScopeDecodesAsUnscopedAndNormalizedKeepsScope() throws {
        let legacy = """
        {"version":2,"views":[{"id":"builtin-blocked","name":"Blocked","kind":"builtin","source":{"query":""}}]}
        """
        let decoded = try SavedViewsDecoder.decode(Data(legacy.utf8))
        XCTAssertNil(decoded.document.view(id: BuiltinViews.blockedID)?.teamScope)
        XCTAssertNil(decoded.document.view(id: BuiltinViews.readyID)?.teamScope)

        var scoped = BuiltinViews.definitions.first { $0.id == BuiltinViews.unassignedID }!
        scoped.teamScope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        scoped.display.pinned = true
        let encoded = try SavedViewsCodec.encode(SavedViewsDocument(views: [scoped]))
        let roundTrip = try SavedViewsDecoder.decode(encoded)
        let normalized = BuiltinViews.normalized(roundTrip.document.views)
        XCTAssertEqual(normalized.first { $0.id == BuiltinViews.unassignedID }?.teamScope,
                       SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway"))
    }

    func testNormalizationStripsScopeFromViewsOutsideTheTwoTeamBuiltins() {
        let scope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        var ready = BuiltinViews.definitions.first { $0.id == BuiltinViews.readyID }!
        ready.teamScope = scope
        var blocked = BuiltinViews.definitions.first { $0.id == BuiltinViews.blockedID }!
        blocked.teamScope = scope
        var customView = custom(id: "mine")
        customView.teamScope = scope
        let normalized = BuiltinViews.normalized([ready, customView, blocked])
        XCTAssertNil(normalized.first { $0.id == BuiltinViews.readyID }?.teamScope)
        XCTAssertNil(normalized.first { $0.id == "mine" }?.teamScope)
        XCTAssertEqual(normalized.first { $0.id == BuiltinViews.blockedID }?.teamScope, scope)
    }

    func testSharedViewsPackageDropsScopeButWholeProfilePackageKeepsIt() throws {
        let scope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        var view = custom(id: "team-blocked")
        view.scope = .teamImported
        view.teamScope = scope
        let document = SavedViewsDocument(views: [view])
        let package = try TeamViewsPackage.export(document, viewIDs: ["team-blocked"])
        let preview = try TeamViewsPackage.preview(
            package,
            into: SavedViewsDocument(views: []),
            baseRevision: 0
        )
        XCTAssertNil(preview.document.view(id: "team-blocked")?.teamScope)

        let store = profileStore()
        var profile = Profile(
            id: "team-sampleorg",
            name: "SampleOrg",
            kind: .team,
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "ann")])
        )
        profile.views = [view]
        try store.applyProfiles(ProfilesDocument(activeProfileID: "team-sampleorg", profiles: [profile]), expectedRevision: 0)
        let exported = try store.exportPackage(profileID: "team-sampleorg")
        let result = try store.importProfile(exported)
        XCTAssertEqual(
            result.snapshot.document.profile(id: "team-sampleorg")?.views.first { $0.id == "team-blocked" }?.teamScope,
            scope
        )
        let imported = try XCTUnwrap(result.snapshot.document.profiles.first { $0.id != "team-sampleorg" })
        XCTAssertEqual(imported.views.first { $0.id == "team-blocked" }?.teamScope, scope)
    }

    // MARK: - Runtime narrowing inputs

    private func localPR(_ repo: String, _ number: Int, author: String) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: .authored, repository: repo, number: number, title: "PR",
            author: author, url: "https://example.com", state: "OPEN", isDraft: false,
            isPinned: false, hasBaseConflicts: false, unresolvedCount: 0, ciStatus: nil,
            checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0, ciIsRunning: false,
            approvalCount: 0, changesRequestedCount: nil, myReviewStatus: nil, jiraTicket: nil,
            milestoneTitle: nil, milestoneKnown: nil, ciWorkflows: nil,
            updatedAt: now, mergedAt: nil
        )
    }

    private func teamContext(org: String = "sampleorg", slug: String = "gateway", members: [String] = ["ann"]) -> TeamContext {
        TeamContext(
            memberSource: .manual,
            members: members.map(TeamMemberEntry.init),
            githubTeam: GitHubTeamCache(org: org, slug: slug)
        )
    }

    func testTeamScopeNarrowingMatchesOrgAndKnownMemberAuthorOrReviewer() {
        let scope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        let candidates = [
            localPR("sampleorg/gateway", 1, author: "ann"),
            localPR("other/repo", 2, author: "ann"),
            localPR("sampleorg/sampleorg", 3, author: "stranger")
        ]
        var requested = PRSnapshot()
        requested.requestedReviewerLogins = ["ann"]
        var reviewed = PRSnapshot()
        reviewed.latestReviewerStates = ["ann": ReviewerVerdict(state: .approved)]
        var teamOnly = PRSnapshot()
        teamOnly.hasTeamReviewRequest = true
        var stranger = PRSnapshot()
        let snapshots = [
            "sampleorg/gateway#1": PRSnapshot(),
            "other/repo#2": PRSnapshot(),
            "sampleorg/sampleorg#3": stranger
        ]
        let result = SavedViewTeamScopeMatcher.evaluate(
            scope: scope,
            teamContext: teamContext(),
            candidates: candidates,
            snapshots: snapshots,
            now: now
        )
        guard case .scoped(let allowed, let complete) = result else {
            return XCTFail("scope should resolve with a usable roster")
        }
        XCTAssertTrue(complete)
        XCTAssertEqual(allowed, ["sampleorg/gateway#1"])
        XCTAssertFalse(allowed.contains("other/repo#2"), "another org is never included")
        XCTAssertFalse(allowed.contains("sampleorg/sampleorg#3"), "an org PR with no member evidence is not included")

        let withRequested = SavedViewTeamScopeMatcher.evaluate(
            scope: scope,
            teamContext: teamContext(),
            candidates: [localPR("sampleorg/sampleorg", 4, author: "stranger")],
            snapshots: ["sampleorg/sampleorg#4": requested],
            now: now
        )
        XCTAssertEqual(withRequested, .scoped(allowed: ["sampleorg/sampleorg#4"], evidenceComplete: true))
        let withReviewed = SavedViewTeamScopeMatcher.evaluate(
            scope: scope,
            teamContext: teamContext(),
            candidates: [localPR("sampleorg/sampleorg", 5, author: "stranger")],
            snapshots: ["sampleorg/sampleorg#5": reviewed],
            now: now
        )
        XCTAssertEqual(withReviewed, .scoped(allowed: ["sampleorg/sampleorg#5"], evidenceComplete: true))
    }

    func testTeamScopeTreatsTeamReviewRequestWithoutRosterEvidenceAsUnknown() {
        var teamOnly = PRSnapshot()
        teamOnly.hasTeamReviewRequest = true
        let result = SavedViewTeamScopeMatcher.evaluate(
            scope: SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway"),
            teamContext: teamContext(),
            candidates: [localPR("sampleorg/sampleorg", 8, author: "stranger")],
            snapshots: ["sampleorg/sampleorg#8": teamOnly],
            now: now
        )
        XCTAssertEqual(result, .scoped(allowed: [], evidenceComplete: false),
                       "a team request without a slug leaves the org's membership unknown, not a confident zero")

        var partial = PRSnapshot()
        partial.incompleteSources = [.reviews]
        let partialResult = SavedViewTeamScopeMatcher.evaluate(
            scope: SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway"),
            teamContext: teamContext(),
            candidates: [localPR("sampleorg/sampleorg", 9, author: "stranger")],
            snapshots: ["sampleorg/sampleorg#9": partial],
            now: now
        )
        XCTAssertEqual(partialResult, .scoped(allowed: [], evidenceComplete: false),
                       "an unread reviewer source must not be reported as a complete zero")
    }

    func testTeamScopeIsUnknownWhenConfigChangedOrRosterUnavailable() {
        let scope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        let snapshot: [String: PRSnapshot] = ["sampleorg/sampleorg#1": PRSnapshot()]
        XCTAssertEqual(
            SavedViewTeamScopeMatcher.evaluate(
                scope: scope,
                teamContext: teamContext(org: "other", slug: "gateway"),
                candidates: [localPR("sampleorg/sampleorg", 1, author: "ann")],
                snapshots: snapshot,
                now: now
            ),
            .unknown
        )
        XCTAssertEqual(
            SavedViewTeamScopeMatcher.evaluate(
                scope: scope,
                teamContext: teamContext(members: []),
                candidates: [localPR("sampleorg/sampleorg", 1, author: "ann")],
                snapshots: snapshot,
                now: now
            ),
            .unknown
        )
        XCTAssertEqual(
            SavedViewTeamScopeMatcher.evaluate(
                scope: scope,
                teamContext: nil,
                candidates: [localPR("sampleorg/sampleorg", 1, author: "ann")],
                snapshots: snapshot,
                now: now
            ),
            .unknown
        )
    }

    func testNamedProfileReadCarriesThatProfilesTeamContext() throws {
        let store = profileStore()
        var doc = ProfilesDocument(activeProfileID: "alpha", profiles: [
            Profile(id: "alpha", name: "Alpha", kind: .team, teamContext: teamContext(org: "sampleorg", slug: "gateway")),
            Profile(id: "beta", name: "Beta", kind: .team, teamContext: teamContext(org: "sampleorg", slug: "other-team", members: ["bob"]))
        ])
        doc.profiles[0].views = BuiltinViews.normalized([])
        doc.profiles[1].views = BuiltinViews.normalized([])
        try store.applyProfiles(doc, expectedRevision: 0)

        let active = ProfilesService.scopedViews(LocalAPIRequest(command: .viewsList), store: store)
        guard case .views(_, _, let activeTeam) = active else { return XCTFail("active read failed") }
        XCTAssertEqual(activeTeam?.githubTeam?.slug, "gateway")

        let namedRequest = LocalAPIRequest(command: .viewsList, profileID: "beta")
        let named = ProfilesService.scopedViews(namedRequest, store: store)
        guard case .views(_, _, let namedTeam) = named else { return XCTFail("named read failed") }
        XCTAssertEqual(namedTeam?.githubTeam?.slug, "other-team")
        XCTAssertEqual(namedTeam?.members.map(\.login), ["bob"])
    }

    func testPinnedDraftKeepsAContextAfterAnotherProfileBecomesActive() throws {
        let store = profileStore()
        let doc = ProfilesDocument(activeProfileID: "alpha", profiles: [
            Profile(id: "alpha", name: "Alpha", kind: .team, teamContext: teamContext(org: "sampleorg", slug: "gateway")),
            Profile(id: "beta", name: "Beta", kind: .team, teamContext: teamContext(org: "sampleorg", slug: "other-team"))
        ])
        try store.applyProfiles(doc, expectedRevision: 0)
        let pinned = ProfileViewsStore(store: store, profileID: { "alpha" })
        let model = SettingsViewsModel(store: pinned)

        var switched = store.snapshot().document
        switched.activeProfileID = "beta"
        _ = try store.applyProfiles(switched, expectedRevision: store.snapshot().revision)

        XCTAssertEqual(model.recommendedViewsContext?.team?.githubTeam?.slug, "gateway",
                       "the draft opened under A evaluates with A's team, not the new active B")
        XCTAssertTrue(model.applyRecommendedViews())
        XCTAssertEqual(model.draft.first { $0.id == BuiltinViews.unassignedID }?.teamScope?.teamSlug, "gateway")
    }

    // MARK: - Runtime narrowing

    private func runtimeRow(repo: String, number: Int, author: String) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: .authored, repository: repo, number: number, title: "PR",
            author: author, url: "https://example.com", state: "open", isDraft: true,
            isPinned: false, hasBaseConflicts: false, unresolvedCount: 0, ciStatus: nil,
            checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0, ciIsRunning: false,
            approvalCount: 0, changesRequestedCount: nil, myReviewStatus: nil, jiraTicket: nil,
            ciWorkflows: nil, updatedAt: now, mergedAt: nil
        )
    }

    private func runtimeCheck(_ id: String) -> MonitorCheckRun {
        MonitorCheckRun(
            id: id, origin: .actionsJob, name: id, workflowName: "CI", runID: "9", runAttempt: 1,
            headOID: "sha1", status: "COMPLETED", conclusion: "SUCCESS", url: nil,
            startedAt: nil, completedAt: nil, isRequired: true, databaseID: 1
        )
    }

    private func runtimeObservation(
        repo: String,
        number: Int,
        requested: [String] = [],
        teamRequested: Bool = false,
        reviewedBy: [String] = [],
        reviewsComplete: Bool = true
    ) -> MonitorPRObservation {
        let parts = repo.split(separator: "/").map(String.init)
        let reference = PullRequestReference(owner: parts[0], repo: parts[1], number: number)
        let header = MonitorHeaderSnapshot(
            state: .open, isDraft: true, title: "PR",
            url: URL(string: "https://github.com/\(repo)/pull/\(number)"),
            headOID: "sha1", baseRefName: "main", headRefName: "feature",
            updatedAt: now, isArchived: false, mergeable: "MERGEABLE",
            mergeStateStatus: "CLEAN", reviewDecision: nil, headRefOID: "sha1"
        )
        let reviews = reviewedBy.map { login in
            MonitorReview(
                id: "R\(number)-\(login)", author: login, authorNodeID: nil, state: "APPROVED",
                body: "", url: nil, submittedAt: now, commitOID: "sha1"
            )
        }
        let observations = MonitorSourceKind.allCases.map { source -> MonitorSourceObservation in
            var payload = MonitorSourcePayload()
            switch source {
            case .header:
                payload.header = header
            case .reviews:
                payload.reviews = reviews
                payload.latestOpinionatedReviews = reviews
            case .reviewThreads:
                payload.reviewThreads = []
            case .reviewRequests:
                var requests = requested.enumerated().map { index, login in
                    MonitorReviewRequest(
                        id: "REQ\(number)-\(index)", targetType: .user, login: login,
                        nodeID: nil, isViewer: false, requestedAt: now
                    )
                }
                if teamRequested {
                    requests.append(MonitorReviewRequest(
                        id: "REQ\(number)-team", targetType: .team, login: "gateway",
                        nodeID: nil, isViewer: false, requestedAt: now
                    ))
                }
                payload.reviewRequests = MonitorReviewRequestSnapshot(
                    requests: requests,
                    events: []
                )
            case .conversationComments:
                payload.conversationComments = []
            case .ci:
                break
            }
            return MonitorSourceObservation(
                source: source,
                isComplete: source == .reviews ? reviewsComplete : true,
                incompleteReason: source == .reviews && !reviewsComplete
                    ? MonitorIncompleteReason(kind: .httpError)
                    : nil,
                payload: payload,
                observedAt: now
            )
        }
        return MonitorPRObservation(
            prNodeID: "PR_\(number)",
            reference: reference,
            observations: observations,
            capturedHeadOID: "sha1",
            capturedAt: now
        )
    }

    private func runtimeSnapshot(_ rows: [LocalPRSnapshot]) -> LocalSnapshot {
        LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: now,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "viewer", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: now, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: now, isLow: false),
            summary: LocalSummarySnapshot(
                authored: rows.count, reviewRequests: 0, mentioned: 0, directMentions: 0,
                mergedLast24h: 0, totalUnresolved: 0, authoredUnresolved: 0, readyToMerge: 0,
                changesRequested: 0, ciFailing: 0, ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: rows, reviewRequests: [], mentioned: [], directMentions: [], mergedLast24h: []
            )
        )
    }

    private func scopedBlockedDefinition() -> SavedViewDefinition {
        var definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.blockedID }!
        definition.blockerRules.treatDraftAsBlocked = true
        definition.teamScope = SavedViewTeamScope(org: "sampleorg", teamSlug: "gateway")
        return definition
    }

    private func runtimeEntry(
        _ observation: MonitorPRObservation, nodeID: String
    ) -> (MonitoredPR, MonitorCICapture) {
        let monitored = MonitoredPR(
            prNodeID: nodeID,
            reference: observation.reference,
            origins: [.authored],
            headOID: "sha1",
            discoveredAt: now,
            lastObservedAt: now
        )
        let check = runtimeCheck("unit-\(nodeID)")
        let capture = MonitorCICapture(
            prNodeID: nodeID, headOID: "sha1", rollupState: "SUCCESS",
            checks: [check], evaluationChecks: [check],
            incompleteReason: nil, requirednessUnavailable: false
        )
        return (monitored, capture)
    }

    func testRuntimeScopedViewNarrowsToOrgAndRosterEvidenceAndReportsUnknown() async throws {
        let rows = [
            runtimeRow(repo: "sampleorg/gateway", number: 1, author: "ann"),
            runtimeRow(repo: "other/repo", number: 2, author: "ann"),
            runtimeRow(repo: "sampleorg/sampleorg", number: 3, author: "stranger"),
            runtimeRow(repo: "sampleorg/sampleorg", number: 4, author: "stranger")
        ]
        let observations = [
            runtimeObservation(repo: "sampleorg/gateway", number: 1),
            runtimeObservation(repo: "other/repo", number: 2),
            runtimeObservation(repo: "sampleorg/sampleorg", number: 3, requested: ["ann"]),
            runtimeObservation(repo: "sampleorg/sampleorg", number: 4, requested: ["bob"])
        ]
        let entries = observations.enumerated().map { index, observation in
            runtimeEntry(observation, nodeID: "PR_\(rows[index].number)")
        }
        let subject = SavedViewsRuntime()
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: observations,
                captures: entries.map { $0.1 },
                deferralReason: nil
            ),
            prs: entries.map { $0.0 },
            at: now
        )

        let scoped = subject.evaluation(
            views: [scopedBlockedDefinition()],
            snapshot: runtimeSnapshot(rows),
            viewer: ViewerContext(login: "viewer"),
            teamContext: teamContext(org: "sampleorg", slug: "gateway", members: ["ann"]),
            now: now,
            calendar: Calendar(identifier: .gregorian),
            openSetComplete: true
        ).views[0]
        XCTAssertTrue(scoped.membershipKnown)
        XCTAssertEqual(
            Set(scoped.prs.map { "\($0.repository)#\($0.number)" }),
            ["sampleorg/gateway#1", "sampleorg/sampleorg#3"],
            "author and requested-reviewer roster evidence both qualify; another org and a non-member do not"
        )

        let mismatched = subject.evaluation(
            views: [scopedBlockedDefinition()],
            snapshot: runtimeSnapshot(rows),
            viewer: ViewerContext(login: "viewer"),
            teamContext: teamContext(org: "other", slug: "gateway", members: ["ann"]),
            now: now,
            calendar: Calendar(identifier: .gregorian),
            openSetComplete: true
        ).views[0]
        XCTAssertFalse(mismatched.membershipKnown, "a scope that no longer matches the profile is unknown")
        XCTAssertTrue(mismatched.prs.isEmpty)
    }

    func testRuntimeScopedViewStaysUnknownWhenAConfirmedMatchCoexistsWithMissingEvidence() async throws {
        let rows = [
            runtimeRow(repo: "sampleorg/gateway", number: 1, author: "ann"),
            runtimeRow(repo: "sampleorg/sampleorg", number: 2, author: "stranger")
        ]
        let observations = [
            runtimeObservation(repo: "sampleorg/gateway", number: 1),
            runtimeObservation(repo: "sampleorg/sampleorg", number: 2, reviewsComplete: false)
        ]
        let entries = observations.enumerated().map { index, observation in
            runtimeEntry(observation, nodeID: "PR_\(rows[index].number)")
        }
        let subject = SavedViewsRuntime()
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: observations,
                captures: entries.map { $0.1 },
                deferralReason: nil
            ),
            prs: entries.map { $0.0 },
            at: now
        )

        let view = subject.evaluation(
            views: [scopedBlockedDefinition()],
            snapshot: runtimeSnapshot(rows),
            viewer: ViewerContext(login: "viewer"),
            teamContext: teamContext(org: "sampleorg", slug: "gateway", members: ["ann"]),
            now: now,
            calendar: Calendar(identifier: .gregorian),
            openSetComplete: true
        ).views[0]
        XCTAssertFalse(view.membershipKnown, "one unread candidate keeps the scoped view's membership unknown")
        XCTAssertTrue(view.prs.isEmpty)
    }

    func testRuntimeScopedViewTreatsTeamRequestWithoutRosterEvidenceAsUnknown() async throws {
        let rows = [runtimeRow(repo: "sampleorg/sampleorg", number: 7, author: "stranger")]
        let observations = [
            runtimeObservation(repo: "sampleorg/sampleorg", number: 7, teamRequested: true)
        ]
        let entries = observations.enumerated().map { index, observation in
            runtimeEntry(observation, nodeID: "PR_\(rows[index].number)")
        }
        let subject = SavedViewsRuntime()
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: observations,
                captures: entries.map { $0.1 },
                deferralReason: nil
            ),
            prs: entries.map { $0.0 },
            at: now
        )

        let view = subject.evaluation(
            views: [scopedBlockedDefinition()],
            snapshot: runtimeSnapshot(rows),
            viewer: ViewerContext(login: "viewer"),
            teamContext: teamContext(org: "sampleorg", slug: "gateway", members: ["ann"]),
            now: now,
            calendar: Calendar(identifier: .gregorian),
            openSetComplete: true
        ).views[0]
        XCTAssertFalse(view.membershipKnown,
                       "a Team review request with no slug does not establish roster membership")
        XCTAssertTrue(view.prs.isEmpty)
    }
}

private extension SettingsViewsModel {
    var recommendedViewsPresetForTesting: RecommendedViews.Preset? {
        recommendedViewsContext?.preset
    }
}

import XCTest
@testable import PRDashboard

/// #74's four templates, as pure values.
///
/// Each case here is a claim the sheet makes to the person: this is what the profile will contain.
/// Nothing is committed, so every failure below is a wrong profile rather than a slow one.
final class ProfileTemplatesTests: XCTestCase {

    func testTemplateDefaultNamesAreFixedEnglishData() {
        for kind in ProfileTemplateKind.allCases {
            XCTAssertTrue(kind.defaultName.unicodeScalars.allSatisfy(\.isASCII),
                          "\(kind) default name must stay English")
            if let outcome = ProfileTemplateFactory.make(kind: kind, input: ProfileTemplateInput()) {
                XCTAssertTrue(outcome.name.unicodeScalars.allSatisfy(\.isASCII),
                              "the stored name must not follow the interface language")
            }
        }
        XCTAssertEqual(ProfileTemplateKind.personalDaily.defaultName, ProfilesDocument.defaultProfileName)
    }

    // MARK: - Personal Daily

    func testPersonalDailyNeedsOnlyItsDefaults() {
        let outcome = ProfileTemplateFactory.make(kind: .personalDaily, input: ProfileTemplateInput())
        let created = try? XCTUnwrap(outcome)
        XCTAssertNotNil(created, "zero required fields: an empty input must still build")
        guard let created else { return }

        XCTAssertEqual(created.name, "Personal Daily")
        XCTAssertEqual(created.id, "personal-daily")
        XCTAssertEqual(created.kind, .personal)
        XCTAssertEqual(created.notificationMode, .normal)
        XCTAssertNil(created.badgePolicy)
        XCTAssertNil(created.teamContext)
        XCTAssertEqual(
            created.pinnedViewIDs,
            [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID, BuiltinViews.milestonesID]
        )
    }

    func testPersonalDailyProfileValueIsOneAStoreWouldAccept() {
        guard let outcome = ProfileTemplateFactory.make(kind: .personalDaily, input: ProfileTemplateInput()) else {
            return XCTFail("expected a profile")
        }
        let profile = outcome.profile()
        XCTAssertTrue(profile.isValidIdentifier)
        XCTAssertTrue(profile.isValidName)
        XCTAssertEqual(profile.pinnedViewCount, 3)
        // Every built-in is present, pinned or not: the profile is a full catalog, not four views.
        XCTAssertEqual(Set(profile.views.map(\.id)), Set(BuiltinViews.orderedIDs))
    }

    // MARK: - Focus Mode

    func testFocusModeMutesNotificationsAndShrinksTheBadge() {
        guard let created = ProfileTemplateFactory.make(kind: .focusMode, input: ProfileTemplateInput()) else {
            return XCTFail("expected a profile")
        }
        XCTAssertEqual(created.notificationMode, .focusMute)
        XCTAssertEqual(created.badgePolicy?.countMode, .blockedOnly)
        XCTAssertEqual(
            created.badgePolicy?.includeViewIds,
            [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID]
        )
        XCTAssertEqual(created.kind, .personal)
    }

    // MARK: - Team Delivery

    func testTeamDeliveryWithOrgAndMembersBecomesHybridWithTheTeamScope() {
        let input = ProfileTemplateInput(
            organization: "SampleOrg",
            teamSlug: "gateway",
            members: ["alice", " bob ", ""],
            blockerRules: BlockerRules(staleHours: 24, unassignedReviewHours: 12)
        )
        guard let created = ProfileTemplateFactory.make(kind: .teamDelivery, input: input) else {
            return XCTFail("expected a profile")
        }
        XCTAssertEqual(created.kind, .team)
        XCTAssertEqual(created.teamContext?.memberSource, .hybrid)
        XCTAssertEqual(created.teamContext?.members.map(\.login), ["alice", "bob"])
        XCTAssertEqual(created.teamContext?.githubTeam?.org, "SampleOrg")
        XCTAssertEqual(created.teamContext?.githubTeam?.slug, "gateway")
        XCTAssertEqual(created.defaultBlockerRules.staleHours, 24)
        XCTAssertEqual(created.defaultBlockerRules.unassignedReviewHours, 12)

        let unassigned = created.views.first { $0.id == BuiltinViews.unassignedID }
        XCTAssertEqual(unassigned?.teamScope?.org, "SampleOrg")
        XCTAssertEqual(unassigned?.teamScope?.teamSlug, "gateway")
        XCTAssertEqual(
            created.pinnedViewIDs,
            [BuiltinViews.milestonesID, BuiltinViews.unassignedID, BuiltinViews.blockedID]
        )
    }

    func testTeamDeliveryThatSkipsTheTeamIsStillSyncable() {
        guard let created = ProfileTemplateFactory.make(kind: .teamDelivery, input: ProfileTemplateInput()) else {
            return XCTFail("expected a profile")
        }
        XCTAssertEqual(created.kind, .team)
        // Skipping the org is "not configured yet", not "somebody will type the roster": the
        // source stays `.githubTeam` with no cache, which the v2 schema accepts and Team Ops
        // reports as a team that still needs its members.
        XCTAssertEqual(created.teamContext?.memberSource, .githubTeam)
        XCTAssertEqual(created.teamContext?.members.count, 0)
        XCTAssertNil(created.teamContext?.githubTeam)
        XCTAssertNil(created.views.first { $0.id == BuiltinViews.unassignedID }?.teamScope)
        // The Team views and the team SLA are there regardless: the profile is usable at once.
        XCTAssertEqual(
            created.pinnedViewIDs,
            [BuiltinViews.milestonesID, BuiltinViews.unassignedID, BuiltinViews.blockedID]
        )
    }

    func testHalfAHalfFilledTeamIsRefused() {
        let orgOnly = ProfileTemplateInput(organization: "SampleOrg")
        XCTAssertEqual(
            ProfileTemplateFactory.issues(for: .teamDelivery, input: orgOnly),
            [.incompleteTeam]
        )
        let slugOnly = ProfileTemplateInput(teamSlug: "gateway")
        XCTAssertEqual(
            ProfileTemplateFactory.issues(for: .teamDelivery, input: slugOnly),
            [.incompleteTeam]
        )
        XCTAssertNil(ProfileTemplateFactory.make(kind: .teamDelivery, input: orgOnly))
    }

    // MARK: - Release Watch

    func testReleaseWatchPinsTheMilestoneItWasBuiltFor() {
        let input = ProfileTemplateInput(
            milestoneRepository: "SampleOrg/sampleorg",
            milestoneTitle: "3.10.0",
            milestoneNumber: 42
        )
        guard let created = ProfileTemplateFactory.make(kind: .releaseWatch, input: input) else {
            return XCTFail("expected a profile")
        }
        XCTAssertEqual(created.kind, .personal)
        XCTAssertEqual(created.watchedMilestone?.repo, "SampleOrg/sampleorg")
        XCTAssertEqual(created.watchedMilestone?.title, "3.10.0")
        XCTAssertEqual(created.watchedMilestone?.number, 42)

        let releaseViews = created.views.filter { $0.kind == .milestone }
        XCTAssertEqual(releaseViews.count, 1)
        XCTAssertEqual(releaseViews.first?.source.milestone, created.watchedMilestone)
        XCTAssertEqual(created.pinnedViewIDs, releaseViews.map(\.id))
        // Everything else is still in the catalog, just not pinned: the person can switch to it.
        XCTAssertEqual(Set(created.views.map(\.id)).count, BuiltinViews.orderedIDs.count + 1)
    }

    func testReleaseWatchRefusesARepositoryThatIsNotOwnerName() {
        let input = ProfileTemplateInput(milestoneRepository: "just-a-name", milestoneTitle: "3.10.0")
        XCTAssertEqual(
            ProfileTemplateFactory.issues(for: .releaseWatch, input: input),
            [.invalidRepository("just-a-name")]
        )
    }

    func testReleaseWatchNeedsATitleEvenWithARepository() {
        let input = ProfileTemplateInput(milestoneRepository: "SampleOrg/sampleorg")
        XCTAssertTrue(
            ProfileTemplateFactory.issues(for: .releaseWatch, input: input).contains(.missingMilestoneTitle)
        )
        XCTAssertNil(ProfileTemplateFactory.make(kind: .releaseWatch, input: input))
    }

    @MainActor
    func testChangingReleaseRepositoryInvalidatesTheSelectedMilestoneIdentity() async throws {
        let directory = milestoneDirectory()
        _ = await directory.openMilestones(in: "sampleorg/repo-a")
        let candidates = InputCandidateSource(repositories: ["sampleorg/repo-a", "sampleorg/repo-b"])
        let model = ProfileTemplateFormModel(directory: directory, candidateSource: { candidates })
        model.setMilestoneOrganization("sampleorg")
        model.setMilestoneRepositoryName("repo-a")

        XCTAssertEqual(model.repositorySuggestions, ["sampleorg/repo-a", "sampleorg/repo-b"])
        let selected = try XCTUnwrap(model.milestoneSuggestions.first)
        model.chooseMilestone(selected)
        XCTAssertEqual(model.input.milestoneNumber, 42)

        model.setMilestoneRepositoryName("repo-b")

        XCTAssertNil(model.milestoneNumber)
        XCTAssertNil(model.input.milestoneNumber, "repo B must not inherit a number selected from repo A")
        XCTAssertEqual(model.milestoneTitle, "", "a picked title belongs to the repository it was read from")
    }

    @MainActor
    func testTypingAnotherCachedMilestoneTitleInvalidatesTheSelectedNumber() async {
        let directory = milestoneDirectory()
        _ = await directory.openMilestones(in: "sampleorg/repo-a")
        let model = ProfileTemplateFormModel(directory: directory)
        model.setMilestoneOrganization("sampleorg")
        model.setMilestoneRepositoryName("repo-a")
        model.chooseMilestone(OpenMilestone(title: "3.10.0", number: 42))

        XCTAssertTrue(model.milestoneSuggestions.contains { $0.title == "3.11.0" })
        model.setMilestoneTitle("3.11.0")

        XCTAssertNil(model.milestoneNumber, "matching another cached title does not transfer the picked number")
        XCTAssertNil(model.input.milestoneNumber)
        XCTAssertEqual(model.milestoneTitle, "3.11.0", "typing a replacement title keeps the person's text")
    }

    @MainActor
    func testOrganizationSuggestionsIncludeRepositoriesAlreadyKnownToTheApp() {
        let candidates = InputCandidateSource(repositories: ["SampleOrg/sampleorg", "example/project"])
        let model = ProfileTemplateFormModel(candidateSource: { candidates })

        XCTAssertEqual(model.organizationSuggestions, ["example", "SampleOrg"])
        XCTAssertEqual(model.repositorySuggestions, [])
    }

    func testTwoReleasesInOneRepositoryGetDistinctViewIDs() {
        let first = MilestoneBinding(repo: "SampleOrg/sampleorg", title: "3.10.0")
        let second = MilestoneBinding(repo: "SampleOrg/sampleorg", title: "3.11.0")
        let firstID = ProfileTemplateFactory.releaseViewID(for: first)
        let secondID = ProfileTemplateFactory.releaseViewID(for: second)
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertTrue(ProfileTemplateFactory.isValidIdentifier(firstID))
        XCTAssertTrue(ProfileTemplateFactory.isValidIdentifier(secondID))
    }

    // MARK: - Names and identifiers

    func testDerivedIdentifierIsLowercaseAndFreeOfSeparators() {
        XCTAssertEqual(ProfileTemplateFactory.identifier(from: "Personal Daily"), "personal-daily")
        XCTAssertEqual(ProfileTemplateFactory.identifier(from: "  SampleOrg   Release  "), "sampleorg-release")
        // A name whose first character cannot start an id is prefixed rather than rejected.
        XCTAssertEqual(ProfileTemplateFactory.identifier(from: "3.10 Release"), "3-10-release")
        XCTAssertEqual(ProfileTemplateFactory.identifier(from: "!!"), "p-profile")
        XCTAssertEqual(ProfileTemplateFactory.identifier(from: "a"), "p-a")
    }

    func testLongNamesAreTruncatedToWhatAProfileMayHold() {
        let long = String(repeating: "release-", count: 20)
        let id = ProfileTemplateFactory.identifier(from: long)
        XCTAssertLessThanOrEqual(id.count, Profile.maxIdentifierLength)
        XCTAssertTrue(ProfileTemplateFactory.isValidIdentifier(id))
    }

    func testATypedIdentifierWinsOverTheDerivedOne() {
        let input = ProfileTemplateInput(name: "Personal Daily", id: "my-daily")
        XCTAssertEqual(
            ProfileTemplateFactory.resolvedIdentifier(.personalDaily, input),
            "my-daily"
        )
    }

    // MARK: - Unique automatic names and identifiers

    func testAutomaticNameAndIdentifierStepAroundExistingProfiles() throws {
        let takenNames: Set<String> = ["Personal Daily"]
        let takenIDs: Set<String> = ["personal-default", "personal-daily"]
        let input = ProfileTemplateInput()

        XCTAssertEqual(
            ProfileTemplateFactory.resolvedName(.personalDaily, input, takenNames: takenNames),
            "Personal Daily (2)"
        )
        XCTAssertEqual(
            ProfileTemplateFactory.resolvedIdentifier(
                .personalDaily,
                input,
                takenNames: takenNames,
                takenIdentifiers: takenIDs
            ),
            "personal-daily-2"
        )
        XCTAssertTrue(
            ProfileTemplateFactory.issues(
                for: .personalDaily,
                input: input,
                takenNames: takenNames,
                takenIdentifiers: takenIDs
            ).isEmpty
        )
        let outcome = try XCTUnwrap(
            ProfileTemplateFactory.make(
                kind: .personalDaily,
                input: input,
                takenNames: takenNames,
                takenIdentifiers: takenIDs
            )
        )
        XCTAssertEqual(outcome.name, "Personal Daily (2)")
        XCTAssertEqual(outcome.id, "personal-daily-2")
        XCTAssertTrue(outcome.profile().isValidName)
        XCTAssertTrue(outcome.profile().isValidIdentifier)
    }

    func testAutomaticIdentifierAvoidsACollisionEvenWhenTheNameIsFree() throws {
        let takenNames: Set<String> = ["My Own"]
        let takenIDs: Set<String> = ["focus-mode", "focus-mode-2"]
        let outcome = try XCTUnwrap(
            ProfileTemplateFactory.make(
                kind: .focusMode,
                input: ProfileTemplateInput(),
                takenNames: takenNames,
                takenIdentifiers: takenIDs
            )
        )
        XCTAssertEqual(outcome.name, "Focus Mode")
        XCTAssertEqual(outcome.id, "focus-mode-3")
    }

    func testLongAutomaticNamesAndIdentifiersStayWithinBoundsAfterCollision() throws {
        let input = ProfileTemplateInput(
            name: String(repeating: "N", count: 47),
            milestoneRepository: "sampleorg/sampleorg",
            milestoneTitle: "3.10"
        )
        let automaticID = ProfileTemplateFactory.identifier(from: input.name)
        let outcome = try XCTUnwrap(
            ProfileTemplateFactory.make(
                kind: .releaseWatch,
                input: input,
                takenIdentifiers: [automaticID]
            )
        )
        XCTAssertEqual(outcome.name, input.name, "a typed name is not rewritten")
        XCTAssertLessThanOrEqual(outcome.id.count, Profile.maxIdentifierLength)
        XCTAssertNotEqual(outcome.id, automaticID)
        XCTAssertTrue(outcome.profile().isValidIdentifier)
    }

    func testAutomaticNameKeepsCountingPastASecondCollision() {
        let input = ProfileTemplateInput()
        XCTAssertEqual(
            ProfileTemplateFactory.resolvedName(
                .personalDaily,
                input,
                takenNames: ["Personal Daily", "Personal Daily (2)"]
            ),
            "Personal Daily (3)"
        )
    }

    func testTypedNameIsNotUniquifiedByTheTemplate() {
        let input = ProfileTemplateInput(name: "Personal Daily")
        XCTAssertEqual(
            ProfileTemplateFactory.resolvedName(
                .personalDaily,
                input,
                takenNames: ["Personal Daily"]
            ),
            "Personal Daily"
        )
        XCTAssertEqual(
            ProfileTemplateFactory.resolvedIdentifier(
                .personalDaily,
                input,
                takenNames: ["Personal Daily"],
                takenIdentifiers: ["personal-daily"]
            ),
            "personal-daily-2",
            "the automatically derived id still avoids an existing id"
        )
    }

    @MainActor
    func testFormModelPreviewAndOutcomeAgreeOnUniqueDefaults() throws {
        let model = ProfileTemplateFormModel(
            takenNames: ["Personal Daily"],
            takenIdentifiers: ["personal-default", "personal-daily"]
        )
        XCTAssertTrue(model.canCreate)
        XCTAssertEqual(model.effectiveName, "Personal Daily (2)")
        XCTAssertEqual(model.effectiveIdentifier, "personal-daily-2")
        let outcome = try XCTUnwrap(model.outcome())
        XCTAssertEqual(outcome.name, model.effectiveName)
        XCTAssertEqual(outcome.id, model.effectiveIdentifier)
    }

    func testAnInvalidTypedIdentifierIsReportedNotSilentlyReplaced() {
        let input = ProfileTemplateInput(name: "Personal Daily", id: "Not Valid")
        XCTAssertEqual(
            ProfileTemplateFactory.issues(for: .personalDaily, input: input),
            [.invalidIdentifier("Not Valid")]
        )
    }

    func testAnOverlongNameIsRefused() {
        let input = ProfileTemplateInput(name: String(repeating: "x", count: 60))
        XCTAssertFalse(ProfileTemplateFactory.issues(for: .personalDaily, input: input).isEmpty)
    }

    private func milestoneDirectory() -> InputDirectory {
        InputDirectory(
            readers: .init(
                organizations: { ["SampleOrg"] },
                teams: { _ in [] },
                milestones: { repository in
                    repository == "sampleorg/repo-a"
                        ? [
                            OpenMilestone(title: "3.10.0", number: 42),
                            OpenMilestone(title: "3.11.0", number: 43)
                        ]
                        : []
                }
            ),
            scope: { "test-account" }
        )
    }
}

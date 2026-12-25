import XCTest
@testable import PRDashboard

/// Who is on the team, resolved once.
///
/// Three sources overlap here — the hand-written roster, the remote team cache and local
/// overrides — and the contract's four-state table is the only place that says which one wins.
/// These tests pin that table, including the case that used to be written backwards: **an
/// explicit sync failure prefers the hand-written roster over a stale cache**. Getting it wrong
/// hides a team that the person did configure.
final class ProfilesMemberResolutionTests: XCTestCase {

    // MARK: - Fixtures

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var expired: Date { now.addingTimeInterval(-(ResolvedMembers.cacheWindow + 3600)) }
    private var fresh: Date { now.addingTimeInterval(-3600) }

    private func context(
        source: MemberSource,
        members: [String] = [],
        overrides: [String: MemberOverride] = [:],
        org: String = "SampleOrg",
        slug: String = "gateway-core",
        syncedAt: Date? = nil,
        logins: [String] = []
    ) -> TeamContext {
        let cache = syncedAt == nil && logins.isEmpty
            ? nil
            : GitHubTeamCache(org: org, slug: slug, lastSyncedAt: syncedAt, logins: logins)
        return TeamContext(
            memberSource: source,
            members: members.map(TeamMemberEntry.init(login:)),
            memberOverrides: overrides,
            githubTeam: cache
        )
    }

    // MARK: - manual

    func testManualRosterIsUsedAsWrittenAndNeverFallsBackToTheNetwork() {
        let resolved = resolveTeamMembers(
            context(source: .manual, members: ["Octocat", "hubot"]),
            sync: .failed(reason: "no permission"),
            now: now
        )

        XCTAssertEqual(resolved.logins, ["Octocat", "hubot"])
        XCTAssertFalse(resolved.isUnavailable)
        XCTAssertFalse(resolved.isStale)
    }

    func testManualRosterWithNoEntriesIsUnavailableRatherThanZeroPeople() {
        let resolved = resolveTeamMembers(context(source: .manual), sync: .notAttempted, now: now)

        XCTAssertTrue(resolved.isUnavailable)
        XCTAssertTrue(resolved.members.isEmpty)
        XCTAssertFalse(resolved.diagnostics.isEmpty)
    }

    // MARK: - github_team

    func testSuccessfulSyncUsesTheRemoteRosterEvenWhenItReplacesSomethingRicher() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, members: ["manual-only"], syncedAt: fresh, logins: ["octocat"]),
            sync: .succeeded(at: now),
            now: now
        )

        // A github_team profile takes the remote roster; the hand-written list is not mixed in.
        XCTAssertEqual(resolved.logins, ["octocat"])
        XCTAssertFalse(resolved.isStale)
    }

    func testCacheInsideTheWindowIsUsedWithoutBeingMarkedStale() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, syncedAt: fresh, logins: ["octocat"]),
            sync: .notAttempted,
            now: now
        )

        XCTAssertEqual(resolved.logins, ["octocat"])
        XCTAssertFalse(resolved.isStale)
        XCTAssertTrue(resolved.diagnostics.isEmpty)
    }

    func testExpiredCacheIsStillUsedButMarkedStale() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, syncedAt: expired, logins: ["octocat"]),
            sync: .notAttempted,
            now: now
        )

        XCTAssertEqual(resolved.logins, ["octocat"])
        XCTAssertTrue(resolved.isStale, "an expired cache answers now, and says it is old")
    }

    func testExplicitSyncFailurePrefersTheHandWrittenRosterOverAStaleCache() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, members: ["hand-written"], syncedAt: expired, logins: ["stale-remote"]),
            sync: .failed(reason: "403 Forbidden"),
            now: now
        )

        // The whole point of errata E8: a failure degrades *to what the person configured*, not
        // to a cache nobody can vouch for.
        XCTAssertEqual(resolved.logins, ["hand-written"])
        XCTAssertFalse(resolved.isUnavailable)
        XCTAssertTrue(
            resolved.diagnostics.contains { $0.message.contains("403") },
            "the failure reason must survive, and the kept cache is diagnostics-only"
        )
        XCTAssertTrue(resolved.diagnostics.contains { $0.message.contains("diagnostics") })
    }

    func testExplicitSyncFailureWithNoHandWrittenRosterIsUnavailableNotTheStaleCache() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, syncedAt: expired, logins: ["stale-remote"]),
            sync: .failed(reason: "403 Forbidden"),
            now: now
        )

        XCTAssertTrue(resolved.isUnavailable)
        XCTAssertTrue(resolved.members.isEmpty, "a cache we cannot vouch for is not a roster")
    }

    func testNeverSyncedFallsBackToTheHandWrittenRoster() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, members: ["hand-written"]),
            sync: .notAttempted,
            now: now
        )

        XCTAssertEqual(resolved.logins, ["hand-written"])
        XCTAssertTrue(resolved.diagnostics.contains { $0.message.contains("never synced") })
    }

    func testNeverSyncedAndNothingHandWrittenIsUnavailablePendingTheFirstSync() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam),
            sync: .notAttempted,
            now: now
        )

        XCTAssertTrue(resolved.isUnavailable)
    }

    func testEmptyRemoteRosterIsNotZeroPeopleWorking() {
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, syncedAt: fresh, logins: []),
            sync: .succeeded(at: now),
            now: now
        )

        XCTAssertTrue(resolved.isUnavailable)
        XCTAssertTrue(resolved.members.isEmpty)
    }

    // MARK: - hybrid

    func testHybridUnionsAndDedupesCaseInsensitivelyKeepingRemoteSpelling() {
        let resolved = resolveTeamMembers(
            context(source: .hybrid, members: ["Octocat", "local-only"], syncedAt: fresh, logins: ["octocat", "hubot"]),
            sync: .succeeded(at: now),
            now: now
        )

        XCTAssertEqual(resolved.logins, ["octocat", "hubot", "local-only"])
        XCTAssertEqual(resolved.logins.count, 3, "Octocat and octocat are one person")
    }

    func testHybridFailureNeverLosesTheHandWrittenHalf() {
        let resolved = resolveTeamMembers(
            context(source: .hybrid, members: ["local-only"], syncedAt: expired, logins: ["stale-remote"]),
            sync: .failed(reason: "timeout"),
            now: now
        )

        XCTAssertEqual(resolved.logins, ["local-only"])
        XCTAssertFalse(resolved.isUnavailable)
    }

    // MARK: - Overrides

    func testOverridesApplyRegardlessOfLoginCasingAndSurviveReplacement() {
        let overrides = ["OCTOCAT": MemberOverride(displayName: "Octo Cat", slaHours: 12)]
        let resolved = resolveTeamMembers(
            context(source: .githubTeam, overrides: overrides, syncedAt: fresh, logins: ["octocat"]),
            sync: .succeeded(at: now),
            now: now
        )

        XCTAssertEqual(resolved.members.first?.displayName, "Octo Cat")
        XCTAssertEqual(resolved.members.first?.slaHours, 12)
    }

    // MARK: - The card types make lies unrepresentable

    func testIncompleteAndNoSampleStatesCarryNoNumber() {
        XCTAssertNil(CardCount.incomplete.number)
        XCTAssertNil(CardCount.unavailable.number)
        XCTAssertNil(MedianHours.noSamples.number)
        XCTAssertNil(MedianHours.incomplete.number)
        XCTAssertEqual(CardCount.value(0).number, 0)
        XCTAssertEqual(MedianHours.hours(0).number, 0)
    }

    func testDocumentOrderIsTheUIOrderAndATimestamplessProfileStillResolves() {
        let old = Profile(id: "a", name: "A", kind: .personal)
        let new = Profile(id: "b", name: "B", kind: .personal, createdAt: now, updatedAt: now)
        let document = ProfilesDocument(activeProfileID: "a", profiles: [new, old])

        XCTAssertEqual(document.profiles.map(\.id), ["b", "a"], "array order wins; timestamps never sort")
        XCTAssertEqual(document.resolvedActiveProfile?.id, "a")
    }

    func testStaleActiveProfileIDFallsBackToTheFirstProfileInsteadOfBlanking() {
        let document = ProfilesDocument(
            activeProfileID: "deleted",
            profiles: [Profile(id: "kept", name: "Kept", kind: .personal)]
        )

        XCTAssertEqual(document.resolvedActiveProfile?.id, "kept")
    }
}

/// The views must never turn "we could not compute this" into "0" (§4.2). The types make that
/// unreachable; this pins the only display mapping so a future view cannot reintroduce it.
final class TeamOpsCardFormatTests: XCTestCase {
    func testValuesPrintAsNumbers() {
        XCTAssertEqual(TeamOpsCardFormat.text(CardCount.value(0)), "0")
        XCTAssertEqual(TeamOpsCardFormat.text(CardCount.value(3)), "3")
        XCTAssertEqual(TeamOpsCardFormat.text(MedianHours.hours(0)), "0h")
        XCTAssertEqual(TeamOpsCardFormat.text(MedianHours.hours(12)), "12h")
    }

    func testNumberlessStatesPrintAsDashNeverZero() {
        XCTAssertEqual(TeamOpsCardFormat.text(CardCount.incomplete), TeamOpsCardFormat.placeholder)
        XCTAssertEqual(TeamOpsCardFormat.text(CardCount.unavailable), TeamOpsCardFormat.placeholder)
        XCTAssertEqual(TeamOpsCardFormat.text(MedianHours.noSamples), TeamOpsCardFormat.placeholder)
        XCTAssertEqual(TeamOpsCardFormat.text(MedianHours.incomplete), TeamOpsCardFormat.placeholder)
        XCTAssertNotEqual(TeamOpsCardFormat.text(CardCount.incomplete), "0")
    }
}

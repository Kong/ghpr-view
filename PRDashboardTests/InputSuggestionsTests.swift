import XCTest
@testable import PRDashboard

final class InputSuggestionsTests: XCTestCase {
    // MARK: - Ranking

    func testPrefixBeatsContainmentBeatsSubsequence() {
        let candidates = ["gateway-core", "kong-gateway", "gawc", "insomnia"]
        XCTAssertEqual(
            CandidateMatching.ranked("gate", candidates: candidates),
            ["gateway-core", "kong-gateway"],
            "a prefix candidate comes first, a containing one second, and a fuzzy one only when nothing better exists"
        )
        XCTAssertEqual(CandidateMatching.ranked("gwcore", candidates: ["gateway-core"]), ["gateway-core"],
                       "letters in order are enough when nothing matches literally")
        XCTAssertEqual(CandidateMatching.ranked("zzz", candidates: candidates), [])
    }

    func testRankingKeepsTheCallersOrderInsideATier() {
        // The source hands over a sorted list; ranking must not re-sort it alphabetically or the
        // person sees the order change under their cursor.
        let candidates = ["Kong/zeta", "Kong/alpha"]
        XCTAssertEqual(CandidateMatching.ranked("kong", candidates: candidates), candidates)
    }

    func testAnEmptyQueryOffersTheHeadOfTheListAndRespectsTheLimit() {
        XCTAssertEqual(CandidateMatching.ranked("", candidates: ["a", "b", "c"], limit: 2), ["a", "b"])
        XCTAssertEqual(CandidateMatching.ranked("  ", candidates: ["a"], limit: 0), [])
    }

    func testDeduplicationIgnoresCaseAndKeepsTheFirstSpelling() {
        XCTAssertEqual(
            CandidateMatching.deduplicated(["Kong", "kong", " Kong ", "", "acme"]),
            ["Kong", "acme"]
        )
    }

    // MARK: - owner/name

    func testSplittingAndRejoiningKeepsTheStoredSpelling() {
        XCTAssertEqual(RepositoryName.organization(of: "Kong/kong"), "Kong")
        XCTAssertEqual(RepositoryName.name(of: "Kong/kong"), "kong")
        XCTAssertEqual(RepositoryName.joined(organization: "Kong", name: "kong"), "Kong/kong")

        XCTAssertEqual(RepositoryName.organization(of: "  kong  "), "kong",
                       "a half-typed value reads as an organization with no repository yet")
        XCTAssertEqual(RepositoryName.name(of: "kong"), "")
        XCTAssertEqual(RepositoryName.joined(organization: "", name: "kong"), "kong")
        XCTAssertEqual(RepositoryName.joined(organization: "Kong", name: ""), "Kong")
    }

    func testALaterSlashStaysInTheName() {
        // Refusing the third segment is the Store's job; swallowing it here would hide the typo.
        XCTAssertEqual(RepositoryName.organization(of: "Kong/kong/extra"), "Kong")
        XCTAssertEqual(RepositoryName.name(of: "Kong/kong/extra"), "kong/extra")
    }

    // MARK: - Candidate source

    func testOrganizationsComeFromCollectedRepositoriesAndCachedTeams() {
        let source = InputCandidateSource(
            repositories: ["Kong/kong", "kong/insomnia", "acme/alpha", "acme/alpha"],
            authors: ["alice"],
            cachedTeams: [.init(org: "zeta", slug: "core")]
        )
        XCTAssertEqual(source.organizations, ["acme", "Kong", "zeta"],
                       "deduplicated case-insensitively and sorted, so the list is stable")
    }

    func testRepositoriesNarrowToOneOrganizationAndNeedOne() {
        let source = InputCandidateSource(repositories: ["Kong/kong", "kong/insomnia", "acme/alpha"])
        XCTAssertEqual(source.repositories(in: "kong"), ["kong/insomnia", "Kong/kong"],
                       "case-insensitive owner match, then the source's own case-insensitive order")
        XCTAssertEqual(source.repositories(in: ""), [],
                       "the parent field has not been answered yet, so the child offers nothing")
        XCTAssertEqual(source.repositories(in: "nobody"), [])
    }

    func testTeamSlugsAndMembersComeFromTheCachedRoster() {
        let source = InputCandidateSource(
            repositories: [],
            authors: ["alice", "bob"],
            cachedTeams: [
                .init(org: "Kong", slug: "gateway-core", logins: ["carol"]),
                .init(org: "Kong", slug: "insomnia", logins: []),
                .init(org: "acme", slug: "gateway-core", logins: ["dave"])
            ]
        )
        XCTAssertEqual(source.teamSlugs(in: "kong"), ["gateway-core", "insomnia"])
        XCTAssertEqual(source.teamSlugs(in: ""), [])
        XCTAssertEqual(
            source.members(inTeamSlug: "gateway-core", organization: "Kong", draftMembers: ["erin"]),
            ["alice", "bob", "carol", "erin"],
            "synced roster, then the draft's own edits, then collected authors — all sorted"
        )
    }

    /// Reviewers are the one login the header rows cannot give: they come from the cache the Views
    /// runtime already evaluates, and they join the same list instead of earning a second one.
    func testReviewersAreOfferedWithAuthorsAndTheCachedRoster() {
        let source = InputCandidateSource(
            authors: ["alice"],
            reviewers: ["bob", "Alice"],
            cachedTeams: [.init(org: "Kong", slug: "core", logins: ["carol"])]
        )
        XCTAssertEqual(
            source.members(inTeamSlug: "core", organization: "Kong"),
            ["Alice", "bob", "carol"],
            "a roster login, a requested/verdict reviewer and an author are one list; the reviewer's spelling wins, as it is the one seen first"
        )
    }
}

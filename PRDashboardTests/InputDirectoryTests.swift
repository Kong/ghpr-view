import XCTest
@testable import PRDashboard

/// The session cache behind the Settings Organization, Team and Milestone lists.
///
/// These pin the three rules the fields depend on: a good answer is remembered for the account that
/// asked for it, a failed read changes nothing, and an answer that arrives after the account changed
/// lands nowhere.
@MainActor
final class InputDirectoryTests: XCTestCase {
    private func directory(
        organizations: @escaping () async throws -> [String] = { [] },
        teams: @escaping (String) async throws -> [String] = { _ in [] },
        milestones: @escaping (String) async throws -> [OpenMilestone] = { _ in [] },
        scope: @escaping () -> String = { "account-a" }
    ) -> InputDirectory {
        InputDirectory(
            readers: InputDirectory.Readers(
                organizations: organizations,
                teams: teams,
                milestones: milestones
            ),
            scope: scope
        )
    }

    func testASuccessfulReadIsRememberedForItsAccount() async {
        let directory = directory(organizations: { ["SampleOrg", "acme"] })

        guard case .success(let names) = await directory.organizations() else {
            return XCTFail("the reader answered")
        }

        XCTAssertEqual(names, ["SampleOrg", "acme"])
        XCTAssertEqual(directory.current.organizations, ["SampleOrg", "acme"])
        XCTAssertTrue(directory.current.organizationsLoaded)
    }

    func testAFailedReadKeepsTheLastGoodAnswer() async {
        var fails = false
        let directory = directory(organizations: {
            if fails { throw InputDirectoryFailure("the network is down") }
            return ["SampleOrg"]
        })
        _ = await directory.organizations()

        fails = true
        guard case .failure = await directory.organizations() else {
            return XCTFail("the second read failed")
        }

        XCTAssertEqual(directory.current.organizations, ["SampleOrg"],
                       "a failure costs the suggestion list nothing: the last good answer stays")
        XCTAssertTrue(directory.current.organizationsLoaded)
    }

    /// A read that was in flight when the account changed must not be committed under the new
    /// account: it was asked with the old token, and it answers about the old account.
    func testAnAnswerFromTheAccountThePersonLeftIsDropped() async {
        var scope = "account-a"
        var pending: CheckedContinuation<[String], Never>?
        let directory = directory(
            organizations: {
                await withCheckedContinuation { continuation in pending = continuation }
            },
            scope: { scope }
        )

        let read = Task { await directory.organizations() }
        while pending == nil { await Task.yield() }
        scope = "account-b"
        pending?.resume(returning: ["SampleOrg"])
        pending = nil

        guard case .failure(let failure) = await read.value else {
            return XCTFail("an answer for the previous account is not an answer")
        }
        XCTAssertTrue(failure.message.contains("changed"))
        XCTAssertTrue(directory.current.organizations.isEmpty)
        XCTAssertFalse(directory.current.organizationsLoaded)
    }

    func testTheNewAccountGetsItsOwnCache() async {
        var scope = "account-a"
        let directory = directory(
            organizations: { scope == "account-a" ? ["SampleOrg"] : ["acme"] },
            scope: { scope }
        )
        _ = await directory.organizations()
        XCTAssertEqual(directory.current.organizations, ["SampleOrg"])

        scope = "account-b"
        guard case .success(let names) = await directory.organizations() else {
            return XCTFail("the second account read")
        }

        XCTAssertEqual(names, ["acme"])
        XCTAssertEqual(directory.current.organizations, ["acme"])
    }

    /// What a page already open may show is decided by the account the fields belong to *now*, not
    /// by the account the last request belonged to. Before the new account has read anything the
    /// answer is empty, which is also what makes the page ask for that read.
    func testWhatIsShownFollowsTheLiveAccount() async {
        var scope = "account-a"
        let directory = directory(
            organizations: { ["SampleOrg"] },
            teams: { _ in ["gateway-core"] },
            scope: { scope }
        )
        _ = await directory.organizations()
        _ = await directory.teams(in: "SampleOrg")
        XCTAssertEqual(directory.current.organizations, ["SampleOrg"])
        XCTAssertEqual(directory.current.teams["sampleorg"], ["gateway-core"])

        scope = "account-b"

        XCTAssertEqual(directory.liveScope, "account-b")
        XCTAssertTrue(directory.current.organizations.isEmpty,
                      "account A's organizations are not account B's to show")
        XCTAssertFalse(directory.current.organizationsLoaded)
        XCTAssertTrue(directory.current.teams.isEmpty)
    }

    func testTeamsAreReadPerOrganization() async {
        var asked: [String] = []
        let directory = directory(teams: { org in
            asked.append(org)
            return org.lowercased() == "sampleorg" ? ["gateway-core", "client"] : []
        })

        guard case .success(let slugs) = await directory.teams(in: "SampleOrg") else {
            return XCTFail("the reader answered")
        }

        XCTAssertEqual(slugs, ["gateway-core", "client"])
        XCTAssertEqual(asked, ["SampleOrg"], "the field's spelling is what is asked for")
        XCTAssertEqual(directory.current.teams["sampleorg"], ["gateway-core", "client"],
                       "the answer is remembered under one normalized organization")
    }

    func testAnEmptyOrganizationIsRefusedBeforeAnyRequest() async {
        var asked = false
        let directory = directory(teams: { _ in
            asked = true
            return []
        })

        guard case .failure = await directory.teams(in: "   ") else {
            return XCTFail("there is no organization to read")
        }
        XCTAssertFalse(asked)
    }

    /// Milestones are read for a repository, so a bare owner or a bare name is refused before a
    /// request is spent on it.
    func testMilestonesNeedAnOwnerAndAName() async {
        var asked = false
        let directory = directory(milestones: { _ in
            asked = true
            return []
        })

        guard case .failure = await directory.openMilestones(in: "sampleorg") else {
            return XCTFail("a bare owner names no repository")
        }
        XCTAssertFalse(asked)

        guard case .success = await directory.openMilestones(in: "SampleOrg/sampleorg") else {
            return XCTFail("a full owner/name is a repository")
        }
        XCTAssertTrue(asked)
        XCTAssertEqual(directory.current.milestones["sampleorg/sampleorg"], [])
    }

    func testDuplicatesAreTrimmedCaseInsensitivelyKeepingTheFirstSpelling() async {
        let directory = directory(organizations: { [" SampleOrg ", "sampleorg", "acme", ""] })

        guard case .success(let names) = await directory.organizations() else {
            return XCTFail("the reader answered")
        }

        XCTAssertEqual(names, ["SampleOrg", "acme"])
    }
}

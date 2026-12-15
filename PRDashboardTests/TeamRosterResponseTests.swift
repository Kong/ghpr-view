import XCTest
@testable import PRDashboard

/// What the team-members bytes mean. The client does the paging; this pins the shape, because a
/// roster that silently loses a person is the failure the whole roster path exists to avoid.
final class TeamRosterResponseTests: XCTestCase {

    private func data(_ json: String) -> Data { Data(json.utf8) }

    func testItReadsTheLoginsInTheOrderGitHubReturnedThem() throws {
        let logins = try TeamRosterResponse.logins(from: data(
            """
            [{"login":"alice","id":1},{"login":"bob","id":2}]
            """
        ))

        XCTAssertEqual(logins, ["alice", "bob"])
    }

    func testAnEmptyPageIsAnEmptyRoster() throws {
        XCTAssertEqual(try TeamRosterResponse.logins(from: data("[]")), [])
    }

    /// Two entries differing only in case are one person; keeping both would split that person's
    /// load in two and show them twice.
    func testLoginsDifferingOnlyInCaseAreOnePerson() throws {
        let logins = try TeamRosterResponse.logins(from: data(
            """
            [{"login":"Alice"},{"login":"alice"},{"login":"ALICE"}]
            """
        ))

        XCTAssertEqual(logins, ["Alice"], "the first spelling wins, so page order cannot flip the casing")
    }

    func testSurroundingWhitespaceIsTrimmedAndBlankEntriesAreRefused() throws {
        XCTAssertEqual(
            try TeamRosterResponse.logins(from: data(#"[{"login":" alice "}]"#)),
            ["alice"]
        )
        XCTAssertThrowsError(try TeamRosterResponse.logins(from: data(#"[{"login":"   "}]"#))) { error in
            XCTAssertEqual(error as? TeamRosterResponse.ParseError, .missingLogin(index: 0))
        }
    }

    func testARowWithoutALoginNamesTheRowItCouldNotRead() throws {
        XCTAssertThrowsError(try TeamRosterResponse.logins(from: data(
            """
            [{"login":"alice"},{"id":2}]
            """
        ))) { error in
            XCTAssertEqual(error as? TeamRosterResponse.ParseError, .missingLogin(index: 1))
        }
    }

    func testSomethingThatIsNotAnArrayIsRefused() {
        XCTAssertThrowsError(try TeamRosterResponse.logins(from: data(#"{"message":"Not Found"}"#))) { error in
            XCTAssertEqual(error as? TeamRosterResponse.ParseError, .notAnArray)
        }
        XCTAssertThrowsError(try TeamRosterResponse.logins(from: data("not json")))
    }
}

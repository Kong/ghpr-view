import XCTest
@testable import PRDashboard

/// Checks the milestone summary contract: counts come from `totalCount` per pull-request
/// state, a closed-but-unmerged pull request never enters the denominator, and an unread
/// count stays unknown instead of turning into zero.
@MainActor
final class MilestoneSummaryTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        MilestoneFixture.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MilestoneFixture.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        MilestoneFixture.reset()
        session = nil
        super.tearDown()
    }

    private func makeClient() -> GitHubAPIClient {
        GitHubAPIClient(token: "fixture-token", session: session)
    }

    private func summary(_ milestone: [String: Any]?,
                         repositoryName: String = "SampleOrg/sampleorg") -> [String: Any] {
        var repository: [String: Any] = ["nameWithOwner": repositoryName]
        if let milestone {
            repository["milestone"] = milestone
        }
        return ["data": ["repository": repository]]
    }

    private func milestone(open: Int?, merged: Int?, closed: Int?,
                           number: Int = 82,
                           title: String = "4.0.0",
                           state: String = "OPEN",
                           dueOn: String? = nil) -> [String: Any] {
        func count(_ value: Int?) -> Any {
            guard let value else { return NSNull() }
            return ["totalCount": value]
        }
        var node: [String: Any] = [
            "number": number,
            "title": title,
            "state": state,
            "openPullRequests": count(open),
            "mergedPullRequests": count(merged),
            "closedPullRequests": count(closed),
        ]
        node["dueOn"] = dueOn ?? NSNull()
        return node
    }

    // MARK: Counts

    func testProgressUsesMergedOverMergedPlusOpen() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 8, merged: 17, closed: 3)))
        let result = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        XCTAssertEqual(result.openCount, 8)
        XCTAssertEqual(result.mergedCount, 17)
        XCTAssertEqual(result.closedUnmergedCount, 3)
        XCTAssertEqual(result.deliveryDenominator, 25)
        XCTAssertEqual(try XCTUnwrap(result.deliveryProgress), 17.0 / 25.0, accuracy: 0.0001)
        XCTAssertTrue(result.hasCompleteCounts)
    }

    /// Real sample: `SampleOrg/sampleorg` milestone 82 has one open pull request and one closed
    /// without being merged. The closed one must stay out of the denominator.
    func testClosedUnmergedStaysOutOfTheDenominator() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 1, merged: 0, closed: 1)))
        let result = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        XCTAssertEqual(result.deliveryDenominator, 1)
        XCTAssertEqual(result.deliveryProgress, 0)
        XCTAssertEqual(result.closedUnmergedCount, 1)
    }

    func testEmptyMilestoneReportsNoProgressRatherThanZeroPercent() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 0, merged: 0, closed: 2)))
        let result = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        XCTAssertEqual(result.deliveryDenominator, 0)
        XCTAssertNil(result.deliveryProgress)
        XCTAssertEqual(result.closedUnmergedCount, 2)
    }

    func testTruncatedListDoesNotChangeTheProgress() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 8, merged: 17, closed: 3)))
        var result = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)
        let before = result.deliveryProgress

        result.listTruncated = true

        XCTAssertEqual(result.deliveryProgress, before)
        XCTAssertEqual(result.deliveryDenominator, 25)
    }

    // MARK: Unknown never becomes zero

    func testUnreadCountStaysUnknownInsteadOfZero() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 4, merged: nil, closed: 1)))
        let result = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        XCTAssertEqual(result.openCount, 4)
        XCTAssertNil(result.mergedCount)
        XCTAssertNotEqual(result.mergedCount, 0)
        XCTAssertNil(result.deliveryDenominator)
        XCTAssertNil(result.deliveryProgress)
        XCTAssertFalse(result.hasCompleteCounts)
    }

    func testGraphQLErrorThrowsInsteadOfReportingEmptyMilestone() async {
        MilestoneFixture.fail(with: summary(nil), errors: [["message": "Something went wrong"]])
        do {
            _ = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)
            XCTFail("A GraphQL error must not produce a summary")
        } catch let error as MonitorTransportError {
            guard case .graphQLErrors(let messages, paths: let paths) = error else {
                return XCTFail("Expected a GraphQL error, got \(error)")
            }
            XCTAssertEqual(messages, ["Something went wrong"])
            XCTAssertEqual(paths, [[]], "the error is reported without a field path")
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testInvisibleMilestoneIsReportedAsNotFound() async {
        MilestoneFixture.respond(with: summary(nil))
        do {
            _ = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)
            XCTFail("A missing milestone must not produce a summary")
        } catch let error as GitHubAPIClient.MilestoneSummaryError {
            XCTAssertEqual(error, .milestoneNotFound(repo: "SampleOrg/sampleorg", number: 82))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testHTTPFailureThrows() async {
        MilestoneFixture.respond(status: 502, body: Data("bad gateway".utf8))
        do {
            _ = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)
            XCTFail("An HTTP failure must not produce a summary")
        } catch let error as MonitorTransportError {
            guard case .http(let status) = error else {
                return XCTFail("Expected an HTTP error, got \(error)")
            }
            XCTAssertEqual(status, 502)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    // MARK: Binding and query shape

    /// A rename must not change which milestone the summary belongs to.
    func testRenamedMilestoneKeepsTheSameBinding() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 2, merged: 5, closed: 0, title: "4.0.0")))
        let before = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        MilestoneFixture.respond(with: summary(milestone(open: 2, merged: 5, closed: 0, title: "4.0.0 (renamed)")))
        let after = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        XCTAssertEqual(before.repoFullName, after.repoFullName)
        XCTAssertEqual(before.number, after.number)
        XCTAssertNotEqual(before.title, after.title)
    }

    func testDueDateAndStateAreMapped() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 1, merged: 1, closed: 0,
                                                        state: "CLOSED",
                                                        dueOn: "2026-01-02T00:00:00Z")))
        let result = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        XCTAssertEqual(result.state, .closed)
        XCTAssertEqual(result.dueOn, DateFormatters.parseISO8601("2026-01-02T00:00:00Z"))
    }

    /// Guards the counting rule itself: the query must ask for pull-request totals per
    /// state, never the issue counters that GitHub also exposes on a milestone and which
    /// combine issues with pull requests.
    func testQueryCountsPullRequestsPerStateOnly() async throws {
        MilestoneFixture.respond(with: summary(milestone(open: 1, merged: 0, closed: 1)))
        _ = try await makeClient().fetchMilestoneSummary(owner: "SampleOrg", name: "sampleorg", number: 82)

        let query = MilestoneFixture.lastQuery ?? ""
        XCTAssertTrue(query.contains("pullRequests(states: [OPEN])"))
        XCTAssertTrue(query.contains("pullRequests(states: [MERGED])"))
        XCTAssertTrue(query.contains("pullRequests(states: [CLOSED])"))
        XCTAssertTrue(query.contains("totalCount"))
        XCTAssertFalse(query.contains("issues(states:"))
        XCTAssertFalse(query.lowercased().contains("openissues"))

        XCTAssertEqual(MilestoneFixture.lastVariables?["owner"] as? String, "SampleOrg")
        XCTAssertEqual(MilestoneFixture.lastVariables?["name"] as? String, "sampleorg")
        XCTAssertEqual(MilestoneFixture.lastVariables?["number"] as? Int, 82)
    }
}

// MARK: - Fixture transport

private final class MilestoneFixture: URLProtocol {
    private static let lock = NSLock()
    private static var response: (status: Int, body: Data)?
    private static var recordedQuery: String?
    private static var recordedVariables: [String: Any]?

    static func reset() {
        lock.lock()
        response = nil
        recordedQuery = nil
        recordedVariables = nil
        lock.unlock()
    }

    static func respond(with body: [String: Any]) {
        respond(status: 200, body: encode(body))
    }

    static func respond(status: Int, body: Data) {
        lock.lock()
        response = (status, body)
        lock.unlock()
    }

    static func fail(with body: [String: Any], errors: [[String: Any]]) {
        var payload = body
        payload["errors"] = errors
        respond(with: payload)
    }

    static var lastQuery: String? {
        lock.lock()
        defer { lock.unlock() }
        return recordedQuery
    }

    static var lastVariables: [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return recordedVariables
    }

    private static func encode(_ body: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let materialized = Self.materializedRequest(from: request)
        if let body = materialized.httpBody,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            Self.lock.lock()
            Self.recordedQuery = object["query"] as? String
            Self.recordedVariables = object["variables"] as? [String: Any]
            Self.lock.unlock()
        }

        Self.lock.lock()
        let response = Self.response
        Self.lock.unlock()

        guard let response else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let http = HTTPURLResponse(
            url: URL(string: "https://api.github.com/graphql")!,
            statusCode: response.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// `URLSession` hands the body over as a stream in some paths; the query is only
    /// readable after materializing it.
    private static func materializedRequest(from request: URLRequest) -> URLRequest {
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        var copy = request
        copy.httpBody = data
        return copy
    }
}

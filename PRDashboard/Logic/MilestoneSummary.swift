import Foundation

/// Delivery progress for one GitHub milestone.
///
/// Every count here comes from `totalCount` on the milestone's pull-request connections.
/// They are never derived from a displayed list: `maxItems` truncation only shortens the
/// list, so counting the list would silently shrink the denominator and inflate progress.
/// `listTruncated` therefore exists only for presentation and never feeds a percentage.
///
/// A `nil` count means "not read yet" and is kept `nil`: reporting it as `0` would show a
/// milestone as empty when the read merely failed.
struct MilestoneSummary: Codable, Equatable {
    enum State: String, Codable {
        case open = "OPEN"
        case closed = "CLOSED"
    }

    /// `owner/repo`. Together with `number` this is the binding: a milestone title is
    /// display-only and may be renamed, while the number stays stable.
    let repoFullName: String
    let number: Int
    var title: String
    /// Kept optional on purpose: if GitHub ever adds a milestone state, decoding it must
    /// degrade to `nil` instead of failing the whole summary. Do not "fix" this into a
    /// non-optional later.
    var state: State?
    var dueOn: Date?
    /// Pull requests in this milestone that are still open.
    var openCount: Int?
    /// Pull requests merged into the base branch.
    var mergedCount: Int?
    /// Pull requests closed without being merged. Listed on its own; never in the denominator.
    var closedUnmergedCount: Int?
    /// Set by the presentation layer when `maxItems` cut the list. Display only.
    var listTruncated: Bool
    var fetchedAt: Date?

    init(
        repoFullName: String,
        number: Int,
        title: String,
        state: State? = nil,
        dueOn: Date? = nil,
        openCount: Int? = nil,
        mergedCount: Int? = nil,
        closedUnmergedCount: Int? = nil,
        listTruncated: Bool = false,
        fetchedAt: Date? = nil
    ) {
        self.repoFullName = repoFullName
        self.number = number
        self.title = title
        self.state = state
        self.dueOn = dueOn
        self.openCount = openCount
        self.mergedCount = mergedCount
        self.closedUnmergedCount = closedUnmergedCount
        self.listTruncated = listTruncated
        self.fetchedAt = fetchedAt
    }

    /// `MERGED` + `OPEN`, i.e. what is still being delivered. Closed-unmerged work never
    /// counts: it will not ship.
    var deliveryDenominator: Int? {
        guard let merged = mergedCount, let open = openCount else { return nil }
        return merged + open
    }

    /// `merged / (merged + open)`.
    ///
    /// `nil` both when a count is unknown and when the milestone has nothing to deliver
    /// (`merged + open == 0`): "no progress to show" must not render as 0 %.
    var deliveryProgress: Double? {
        guard let merged = mergedCount, let denominator = deliveryDenominator, denominator > 0 else {
            return nil
        }
        return Double(merged) / Double(denominator)
    }

    /// True only when every count was read. A partial summary is still usable but must be
    /// presented as unknown where a count is missing.
    var hasCompleteCounts: Bool {
        openCount != nil && mergedCount != nil && closedUnmergedCount != nil
    }
}

// MARK: - Acquisition

extension GitHubAPIClient {
    enum MilestoneSummaryError: LocalizedError, Equatable {
        case milestoneNotFound(repo: String, number: Int)
        case unusableResponse(String)

        var errorDescription: String? {
            switch self {
            case .milestoneNotFound(let repo, let number):
                return String(localized: "Milestone #\(number) was not found in \(repo).")
            case .unusableResponse(let detail):
                return String(localized: "Could not read the milestone summary: \(detail)")
            }
        }
    }

    /// One milestone, its three pull-request totals, and nothing else.
    ///
    /// `pullRequests(states:)` counts pull requests only. It deliberately does not use
    /// `Milestone.openIssues`/`closedIssues` or the REST `open_issues` counter: those
    /// combine issues and pull requests, so a milestone that also tracks issues would
    /// produce a wrong denominator.
    static let milestoneSummaryQuery = """
    query MilestoneSummary($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        nameWithOwner
        milestone(number: $number) {
          number
          title
          state
          dueOn
          openPullRequests: pullRequests(states: [OPEN]) {
            totalCount
          }
          mergedPullRequests: pullRequests(states: [MERGED]) {
            totalCount
          }
          closedPullRequests: pullRequests(states: [CLOSED]) {
            totalCount
          }
        }
      }
    }
    """

    /// Reads the counts for one milestone.
    ///
    /// Any transport or GraphQL error is surfaced as a thrown error and never as counts of
    /// zero: the caller keeps its previous summary and marks it stale. A milestone that is
    /// not visible to the signed-in account arrives as `null` and is reported as
    /// `milestoneNotFound`.
    func fetchMilestoneSummary(
        owner: String,
        name: String,
        number: Int,
        fetchedAt: Date = Date()
    ) async throws -> MilestoneSummary {
        let data = try await monitorExecuteGraphQL(
            query: Self.milestoneSummaryQuery,
            operation: "MilestoneSummary",
            variables: ["owner": owner, "name": name, "number": number]
        )

        let response: Response
        do {
            response = try JSONDecoder.githubDecoder.decode(Response.self, from: data)
        } catch {
            throw MilestoneSummaryError.unusableResponse(error.localizedDescription)
        }

        let repoFullName = "\(owner)/\(name)"
        guard let repository = response.data?.repository else {
            throw MilestoneSummaryError.unusableResponse("repository missing from the response")
        }
        guard let milestone = repository.milestone else {
            throw MilestoneSummaryError.milestoneNotFound(repo: repoFullName, number: number)
        }

        return MilestoneSummary(
            repoFullName: repository.nameWithOwner ?? repoFullName,
            number: milestone.number,
            title: milestone.title,
            state: MilestoneSummary.State(rawValue: milestone.state),
            dueOn: milestone.dueOn,
            openCount: milestone.openPullRequests?.totalCount,
            mergedCount: milestone.mergedPullRequests?.totalCount,
            closedUnmergedCount: milestone.closedPullRequests?.totalCount,
            listTruncated: false,
            fetchedAt: fetchedAt
        )
    }

    private struct Response: Decodable {
        struct Data: Decodable {
            var repository: Repository?
        }

        struct Repository: Decodable {
            var nameWithOwner: String?
            var milestone: Milestone?
        }

        struct Milestone: Decodable {
            struct Count: Decodable {
                var totalCount: Int
            }

            var number: Int
            var title: String
            var state: String
            var dueOn: Date?
            var openPullRequests: Count?
            var mergedPullRequests: Count?
            var closedPullRequests: Count?
        }

        var data: Data?
    }
}

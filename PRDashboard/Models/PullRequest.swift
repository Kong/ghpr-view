import Foundation

enum PRCategory: String, Codable {
    case authored       // PRs created by user
    case assigned
    case reviewRequest  // PRs where user is requested reviewer
    case mentioned      // PRs related via body/comments/cross references
    case directMention  // PRs outside the normal lists with pending @username mentions

    var isMyPR: Bool { self == .authored || self == .assigned }
}

enum PRState: String, Codable {
    case open = "OPEN"
    case closed = "CLOSED"
    case merged = "MERGED"
}

enum CIStatus: String, Codable {
    case success = "SUCCESS"
    case pending = "PENDING"
    case failure = "FAILURE"
    case expected = "EXPECTED"
    case unknown = "UNKNOWN"  // GitHub says FAILURE but we reached limit without finding failures
}

/// GitHub review state from API
enum ReviewState: String, Codable {
    case approved = "APPROVED"
    case changesRequested = "CHANGES_REQUESTED"
    case commented = "COMMENTED"
    case pending = "PENDING"
    case dismissed = "DISMISSED"
}

enum ReviewAttention: String, Codable {
    case needed, excluded, unknown

    static func evaluate(
        requested: Bool?,
        lastReview: ReviewState?,
        reviewedHead: String?,
        currentHead: String?,
        diffChanged: Bool?
    ) -> Self {
        guard let lastReview else {
            guard let requested else { return .unknown }
            return requested ? .needed : .excluded
        }
        if lastReview != .changesRequested && requested == false { return .excluded }
        guard let reviewedHead, let currentHead else { return .unknown }
        if reviewedHead == currentHead || diffChanged == false { return .excluded }
        guard diffChanged == true else { return .unknown }
        return lastReview == .changesRequested || requested == true ? .needed : .unknown
    }
}

/// Display status for my review on review-requested PRs
enum MyReviewStatus: String, Codable {
    case waiting           // No review or COMMENTED/PENDING/DISMISSED
    case changesRequested  // CHANGES_REQUESTED, not resolved
    case changesResolved   // CHANGES_REQUESTED but newer commit pushed
    case approved          // APPROVED
}

struct CIWorkflowInfo: Codable, Equatable {
    let name: String
    let isWorkflow: Bool  // true = GitHub Actions workflow, false = standalone check/status
    var successCount: Int
    var failureCount: Int
    var pendingCount: Int

    var totalCount: Int { successCount + failureCount + pendingCount }

    var status: CIStatus {
        if failureCount > 0 { return .failure }
        if pendingCount > 0 { return .pending }
        if successCount > 0 { return .success }
        return .expected
    }
}

struct CIExtendedInfo: Codable, Equatable {
    var isRunning: Bool
    var workflows: [CIWorkflowInfo]
}

struct IssueCommentSummary: Identifiable, Codable, Equatable {
    let id: String
    let author: String
    let body: String
    let createdAt: Date
    var lastEditedAt: Date? = nil
}

enum PRSubscriptionError: LocalizedError {
    case invalidLink, notFound, unavailable
    case storage(String?)

    var errorDescription: String? {
        switch self {
        case .invalidLink: return String(localized: "Enter a GitHub pull request URL.")
        case .notFound: return String(localized: "The pull request is unavailable to the signed-in account.")
        case .unavailable: return String(localized: "Could not save the subscription. Check the signed-in account and try again.")
        case .storage(let message): return message ?? String(localized: "Activity history could not be saved.")
        }
    }
}

struct PullRequestReference: Hashable, Codable {
    static func parseGitHubPRLink(_ link: String) -> Self? {
        guard let url = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.path.split(separator: "/")
        let slug = #"^[A-Za-z0-9_.-]+$"#
        guard parts.count == 4 || (parts.count == 5 && ["files", "commits", "checks", "conversation"].contains(String(parts[4]))),
              parts[2] == "pull",
              parts[0].range(of: slug, options: .regularExpression) != nil,
              parts[1].range(of: slug, options: .regularExpression) != nil,
              let number = Int(parts[3]), number > 0, number <= Int(Int32.max) else { return nil }
        return Self(owner: String(parts[0]), repo: String(parts[1]), number: number)
    }

    let owner: String
    let repo: String
    let number: Int

    var repoFullName: String {
        "\(owner)/\(repo)"
    }

    /// Stable identifier matching `PullRequest.pinIdentifier` (e.g. "owner/repo#123").
    var identifier: String {
        "\(repoFullName)#\(number)"
    }

    /// Canonical ordering: by owner, then repo (both ascending), then number.
    /// `newestFirst` flips the number comparison so callers that want recent PRs
    /// to surface first (higher number ≈ more recent within a repo) share one rule.
    static func ordered(_ lhs: PullRequestReference, _ rhs: PullRequestReference, newestFirst: Bool) -> Bool {
        if lhs.owner != rhs.owner { return lhs.owner < rhs.owner }
        if lhs.repo != rhs.repo { return lhs.repo < rhs.repo }
        return newestFirst ? lhs.number > rhs.number : lhs.number < rhs.number
    }
}

struct DirectMentionState: Codable, Equatable {
    var pendingCount: Int
}

struct DirectMentionSourceSnapshot: Codable, Equatable {
    var updatedAt: Date
    var lastEditedAt: Date?
    var commentCount: Int
    var latestCommentID: String?
    var latestCommentLastEditedAt: Date?
}

struct DirectMentionTrackingEntry: Codable, Equatable {
    let prID: Int
    let reference: PullRequestReference
    var pullRequest: PullRequest
    var source: DirectMentionSourceSnapshot
    var state: DirectMentionState
    var lastSeenAt: Date
}


struct GitHubLabel: Codable, Equatable, Hashable {
    let name: String
    let color: String?
}

struct GitHubMilestone: Codable, Equatable, Hashable {
    let title: String
}

/// What a read told us about a pull request's milestone.
///
/// Three states, because "no title" is not one fact: a successful answer that said "no milestone"
/// and a read that could not answer are different, and only the first may exclude the pull request
/// from a milestone view. `String` raw values so the state survives `pr_cache.json`; `missing` (a
/// cache written before this field existed) decodes as `nil` and is read as `.unknown`.
enum MilestoneEvidence: String, Codable, Equatable {
    /// The answer was a milestone, whose title `githubMilestone` carries.
    case known
    /// The answer was "no milestone".
    case confirmedNone
    /// No answer: the field was rejected, malformed, or never asked in this read.
    case unknown
}

enum EarlierPRConversation: Codable, Equatable {
    case speaker(String)
    case noHumanComment
    case unavailable
}

struct PullRequest: Identifiable, Codable, Equatable {
    static let conversationCommentSampleSize = 20

    let id: Int
    var graphqlNodeId: String? = nil
    let number: Int
    let title: String
    let author: String
    let authorAvatarURL: URL?
    let repositoryOwner: String
    let repositoryName: String
    var repositoryIsArchived: Bool? = nil
    let url: URL
    let state: PRState
    var isDraft: Bool
    let createdAt: Date
    let updatedAt: Date
    let mergedAt: Date?
    let body: String?
    let conversationComments: [IssueCommentSummary]
    var lastCommitAt: Date?
    var headCommitOid: String? {
        didSet {
            // CI and hover refreshes can discover a new head without review evidence.
            if headCommitOid != oldValue && belongsToReviews {
                reviewAttention = .unknown
            }
        }
    }
    var baseRefName: String? = nil
    var headRefName: String? = nil
    var baseNeedsUpdate: Bool? = nil
    var approvalAuthors: [String]? = nil
    var changesRequestedAuthors: [String]? = nil
    var reviewThreads: [ReviewThread]
    var category: PRCategory
    let hasBaseConflicts: Bool
    var ciStatus: CIStatus?
    var checkSuccessCount: Int
    var checkFailureCount: Int
    var checkPendingCount: Int
    var githubCIState: String?  // Raw state from GitHub: "SUCCESS", "FAILURE", "PENDING", etc.
    var myLastReviewState: ReviewState?
    var myLastReviewAt: Date?
    var myLastReviewCommitOID: String? = nil
    var viewerReviewRequested: Bool? = nil
    var reviewAttention: ReviewAttention? = nil
    var isAlsoInReviews: Bool? = nil
    var reviewRequestedAt: Date?
    var myThreadsAllResolved: Bool
    var approvalCount: Int
    var changesRequestedCount: Int?
    var ciExtendedInfo: CIExtendedInfo?
    var jiraTicket: String? = nil
    var jiraTitle: String? = nil
    var jiraLabels: [String]? = nil
    var jiraStatusName: String? = nil
    var jiraStatusCategoryKey: String? = nil
    var jiraUpdatedAt: Date? = nil
    var jiraMetadataFetchedAt: Date? = nil
    var isOpenInCmux: Bool? = nil
    var mentionCount: Int? = nil
    var githubLabels: [GitHubLabel]? = nil
    var githubMilestone: GitHubMilestone? = nil
    /// Nil in a cache written before this field existed; read that as `.unknown`, never as "no
    /// milestone", so an old cache cannot silently drop rows from a milestone view.
    var milestoneEvidence: MilestoneEvidence? = nil
    var jiraProjectKey: String? = nil
    var earlierConversation: EarlierPRConversation? = nil
 

    var ciIsRunning: Bool { ciExtendedInfo?.isRunning ?? false }
    var ciWorkflows: [CIWorkflowInfo] { ciExtendedInfo?.workflows ?? [] }
    var failedWorkflowNames: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for workflow in ciWorkflows where workflow.isWorkflow && workflow.status == .failure {
            guard seen.insert(workflow.name.lowercased()).inserted else { continue }
            result.append(workflow.name)
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
    var ciIsInFlight: Bool {
        ciStatus == .pending || checkPendingCount > 0 || ciIsRunning
    }

    func meetsReadyToMergeCriteria(minimumApprovals: Int) -> Bool {
        approvalCount >= max(minimumApprovals, 1) &&
            ciStatus == .success &&
            (changesRequestedCount ?? 0) == 0
    }

    var checkTotalCount: Int {
        checkSuccessCount + checkFailureCount + checkPendingCount
    }

    /// Author work in the current PR round. Reading a comment does not answer it.
    var needsMyAuthoredAttention: Bool {
        guard category == .authored, state == .open else { return false }
        if ciStatus == .failure || hasBaseConflicts || baseNeedsUpdate == true
            || (changesRequestedCount ?? 0) > 0 {
            return true
        }
        if reviewThreads.contains(where: { thread in
            guard thread.isUnresolved, let speaker = thread.latestCommentAuthor else { return false }
            return speaker.caseInsensitiveCompare(author) != .orderedSame
        }) {
            return true
        }

        return latestHumanConversationLogin.map { $0.caseInsensitiveCompare(author) != .orderedSame } ?? false
    }

    // The PR conversation has no per-thread resolution. Its latest human speaker
    // determines whether the author still owes a reply.
    var latestHumanConversationLogin: String? {
        if let latest = conversationComments.lazy
            .filter({ !PRActivityEngine.isBotLogin($0.author) })
            .max(by: { $0.createdAt < $1.createdAt }) {
            return latest.author
        }
        if case .speaker(let login) = earlierConversation { return login }
        return nil
    }

    var earlierConversationNeedsRead: Bool {
        if earlierConversation == .unavailable { return true }
        // Legacy cache entries with a full bot-only page have no pagination answer yet.
        return earlierConversation == nil && conversationComments.count >= Self.conversationCommentSampleSize
            && latestHumanConversationLogin == nil
    }

    var unresolvedCount: Int {
        reviewThreads.lazy.filter(\.isUnresolved).count
    }

    var unreadUnresolvedCount: Int {
        reviewThreads.lazy.filter(\.isUnreadUnresolved).count
    }

    var readUnresolvedCount: Int {
        reviewThreads.lazy.filter(\.isReadUnresolved).count
    }

    var repoFullName: String {
        "\(repositoryOwner)/\(repositoryName)"
    }

    var hasHoverDetailMetadata: Bool {
        graphqlNodeId != nil &&
            baseRefName != nil &&
            headRefName != nil
    }

    /// Stable identifier used for pinning (e.g. "owner/repo#123")
    var pinIdentifier: String {
        "\(repoFullName)#\(number)"
    }

    var belongsToReviews: Bool {
        category == .reviewRequest || (category == .assigned && isAlsoInReviews == true)
    }

    var needsMyReviewAttention: Bool {
        belongsToReviews && state == .open && !isDraft && reviewAttention == .needed
    }

    /// Computed review status for review-requested PRs (returns nil for authored PRs)
    var myReviewStatus: MyReviewStatus? {
        guard belongsToReviews else { return nil }
        guard let state = myLastReviewState else { return .waiting }

        switch state {
        case .approved:
            return .approved
        case .changesRequested:
            // Condition 1: All my threads are resolved
            if myThreadsAllResolved {
                return .changesResolved
            }
            // Condition 2: New commit pushed after our review
            if let reviewedAt = myLastReviewAt,
               let commitAt = lastCommitAt,
               commitAt > reviewedAt {
                return .changesResolved
            }
            // Condition 3: Re-requested for review after our last review
            if let requestedAt = reviewRequestedAt,
               let reviewedAt = myLastReviewAt,
               requestedAt > reviewedAt {
                return .changesResolved
            }
            return .changesRequested
        case .dismissed:
            // DISMISSED means my review was resolved/dismissed by author or others
            return .changesResolved
        case .commented, .pending:
            return .waiting
        }
    }

    static func == (lhs: PullRequest, rhs: PullRequest) -> Bool {
        lhs.id == rhs.id
    }
}

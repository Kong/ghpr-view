import Darwin
import Foundation

enum LocalAPIProtocol {
    static let schemaVersion = 2
}

enum LocalAPICommand: String, CaseIterable, Codable {
    case ping
    case snapshot
    case pr
    case importReview = "import_review"
    // Saved Views F. snake_case matches `import_review`; the wire field names inside the
    // payloads stay camelCase, like `schemaVersion` and `pullRequest`.
    case viewsList = "views_list"
    case viewQuery = "view_query"
    case milestoneSummary = "milestone_summary"
    case prsSearch = "prs_search"
    case viewDigest = "view_digest"
    // Phase 2 (contract v2.10 §5.1). Flat snake_case, like the Saved Views commands: the wire
    // convention is `views_list`, not `views.list`, so the profile family follows it.
    case profilesList = "profiles_list"
    case profileUse = "profile_use"
    // Phase 3 (#52). Same flat snake_case family; each one writes through the store's lock and
    // compare-and-swap, never around it.
    case profileCreate = "profile_create"
    case profileUpdate = "profile_update"
    case profileImport = "profile_import"
    case profileExport = "profile_export"
    /// Phase 4 (#81). Whole-profile apply: the editable form of an exported package, written
    /// through the same lock and compare-and-swap as every other profile write.
    case profileApply = "profile_apply"
    case teamLoad = "team_load"
    case teamBottlenecks = "team_bottlenecks"
}

/// The commands that belong to the Saved Views surface, so callers can ask "is this one of
/// mine?" without a second list drifting out of date.
extension LocalAPICommand {
    var isSavedViewsCommand: Bool {
        switch self {
        case .viewsList, .viewQuery, .milestoneSummary, .prsSearch, .viewDigest: return true
        case .ping, .snapshot, .pr, .importReview, .profilesList, .profileUse, .teamLoad,
             .teamBottlenecks, .profileCreate, .profileUpdate, .profileImport, .profileExport,
             .profileApply:
            return false
        }
    }
}

/// Phase 2. Same reason as `isSavedViewsCommand`: one place answers "is this mine", so a new
/// command cannot be added to the enum and forgotten by a second list.
extension LocalAPICommand {
    var isProfileCommand: Bool {
        switch self {
        case .profilesList, .profileUse, .profileCreate, .profileUpdate, .profileImport,
             .profileExport, .profileApply:
            return true
        default: return false
        }
    }

    var isTeamOpsCommand: Bool {
        switch self {
        case .teamLoad, .teamBottlenecks: return true
        default: return false
        }
    }

    /// Commands that read a profile-scoped snapshot. Contract v2.10 §5.2 names seven; `ping` has
    /// no profile semantics and `import_review` writes the existing import path.
    var readsProfileScope: Bool {
        switch self {
        case .snapshot, .pr, .viewsList, .viewQuery, .milestoneSummary, .prsSearch, .viewDigest:
            return true
        case .ping, .importReview, .profilesList, .profileUse, .profileCreate, .profileUpdate,
             .profileImport, .profileExport, .profileApply, .teamLoad, .teamBottlenecks:
            return false
        }
    }
}

struct LocalAPIRequest: Codable, Equatable {
    let command: String
    let repository: String?
    let number: Int?
    let review: LocalReviewImportPayload?
    // Saved Views F. All optional and additive: an old client's request encodes exactly as it
    // did before, because a nil field is omitted.
    let viewKind: String?
    let viewID: String?
    let query: String?
    let milestone: String?
    let filters: [String]?
    let detailLevel: String?
    let scope: String?
    let limit: Int?
    let includeMerged: Bool?
    let includeLocalNote: Bool?
    /// `release` or `standup`, for `view_digest`.
    let template: String?
    /// A real protocol field, not a local shortcut: the app throttles the refresh it triggers.
    let refresh: Bool?
    /// Phase 2. `nil` = the active profile, which is what every older client means by saying
    /// nothing, so an old request keeps encoding byte-for-byte as it did (contract v2.10 §5.2).
    let profileID: String?
    /// Phase 2. The revision the caller prepared this write against. Absent means "do not guard"
    /// for a first write and "retry with what the conflict reported" for `profile_use` (§5.4);
    /// the store's compare-and-swap is what makes the value worth carrying.
    let expectedRevision: UInt64?
    // Phase 3 (#52). The fields a create or edit carries, flat like the rest of the wire: a
    // nested payload would need its own decoder and its own validation, and the store's rules are
    // the only ones either surface should speak.
    let profileName: String?
    /// `personal` or `team`.
    let profileKind: String?
    let profileIcon: String?
    let profileAccent: String?
    let profileNotificationMode: String?
    /// Hand-written roster for a team profile, one login per entry.
    let profileMembers: [String]?
    /// A whole `.ghpr-profile.json` package, as the text the caller read from a file.
    let package: String?
    /// `profile_apply` only: validate and report without writing. Absent means write.
    let dryRun: Bool?

    init(
        command: LocalAPICommand,
        repository: String? = nil,
        number: Int? = nil,
        review: LocalReviewImportPayload? = nil,
        viewKind: String? = nil,
        viewID: String? = nil,
        query: String? = nil,
        milestone: String? = nil,
        filters: [String]? = nil,
        detailLevel: String? = nil,
        scope: String? = nil,
        limit: Int? = nil,
        includeMerged: Bool? = nil,
        includeLocalNote: Bool? = nil,
        template: String? = nil,
        refresh: Bool? = nil,
        profileID: String? = nil,
        expectedRevision: UInt64? = nil,
        profileName: String? = nil,
        profileKind: String? = nil,
        profileIcon: String? = nil,
        profileAccent: String? = nil,
        profileNotificationMode: String? = nil,
        profileMembers: [String]? = nil,
        package: String? = nil,
        dryRun: Bool? = nil
    ) {
        self.init(
            command: command.rawValue,
            repository: repository,
            number: number,
            review: review,
            viewKind: viewKind,
            viewID: viewID,
            query: query,
            milestone: milestone,
            filters: filters,
            detailLevel: detailLevel,
            scope: scope,
            limit: limit,
            includeMerged: includeMerged,
            includeLocalNote: includeLocalNote,
            template: template,
            refresh: refresh,
            profileID: profileID,
            expectedRevision: expectedRevision,
            profileName: profileName,
            profileKind: profileKind,
            profileIcon: profileIcon,
            profileAccent: profileAccent,
            profileNotificationMode: profileNotificationMode,
            profileMembers: profileMembers,
            package: package,
            dryRun: dryRun
        )
    }

    init(
        command: String,
        repository: String? = nil,
        number: Int? = nil,
        review: LocalReviewImportPayload? = nil,
        viewKind: String? = nil,
        viewID: String? = nil,
        query: String? = nil,
        milestone: String? = nil,
        filters: [String]? = nil,
        detailLevel: String? = nil,
        scope: String? = nil,
        limit: Int? = nil,
        includeMerged: Bool? = nil,
        includeLocalNote: Bool? = nil,
        template: String? = nil,
        refresh: Bool? = nil,
        profileID: String? = nil,
        expectedRevision: UInt64? = nil,
        profileName: String? = nil,
        profileKind: String? = nil,
        profileIcon: String? = nil,
        profileAccent: String? = nil,
        profileNotificationMode: String? = nil,
        profileMembers: [String]? = nil,
        package: String? = nil,
        dryRun: Bool? = nil
    ) {
        self.command = command
        self.repository = repository
        self.number = number
        self.review = review
        self.viewKind = viewKind
        self.viewID = viewID
        self.query = query
        self.milestone = milestone
        self.filters = filters
        self.detailLevel = detailLevel
        self.scope = scope
        self.limit = limit
        self.includeMerged = includeMerged
        self.includeLocalNote = includeLocalNote
        self.template = template
        self.refresh = refresh
        self.profileID = profileID
        self.expectedRevision = expectedRevision
        self.profileName = profileName
        self.profileKind = profileKind
        self.profileIcon = profileIcon
        self.profileAccent = profileAccent
        self.profileNotificationMode = profileNotificationMode
        self.profileMembers = profileMembers
        self.package = package
        self.dryRun = dryRun
    }
}

enum LocalAPIErrorCode: String, Codable {
    case invalidRequest = "invalid_request"
    case unsupportedCommand = "unsupported_command"
    case internalError = "internal_error"
    case unauthorizedPeer = "unauthorized_peer"
    case notFound = "not_found"
    case invalidFilter = "invalid_filter"
    case dataUnavailable = "data_unavailable"
    // Phase 2 (contract v2.10 §5.3). New cases are additive on the wire: the payload carries
    // `code` as a String (see `LocalAPIErrorPayload`), not this enum, so an older decoder does
    // not fail on a code it has never seen.
    case profileNotFound = "profile_not_found"
    case profileReadOnly = "profile_read_only"
    case profileInvalid = "profile_invalid"
    case profileRevisionConflict = "profile_revision_conflict"
}

struct LocalAPIErrorPayload: Codable, Equatable {
    let code: String
    let message: String
    /// Structured facts a script can act on, so nobody has to parse the message.
    let details: LocalAPIErrorDetails?

    init(code: String, message: String, details: LocalAPIErrorDetails? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }
}

/// Validation failure for an `import_review` request. Maps to `invalid_request`.
enum LocalReviewImportError: Error, Equatable {
    case invalid(String)

    var message: String {
        switch self {
        case .invalid(let detail):
            return detail
        }
    }
}

struct LocalReviewImportFinding: Codable, Equatable {
    let file: String
    let startLine: Int
    let endLine: Int
    let side: DiffSide
    let title: String
    let summary: String
    let why: String?
    let suggestedFix: String?
    let background: String?
    let quotedCode: String?
    let severity: ReviewSeverity
    let confidence: Double
    let category: String
}

struct LocalReviewImportPayload: Codable, Equatable {
    let baseSHA: String
    let headSHA: String
    let engine: String
    let overviewMarkdown: String
    let findings: [LocalReviewImportFinding]
}

struct LocalReviewImportResult: Codable, Equatable {
    let runID: String
    let repository: String
    let number: Int
    let headSHA: String
    let findingCount: Int
    let importedAt: Date
    let alreadyImported: Bool
}

/// Phase 2 (contract v2.10 §5.1/§5.5). One profile as the socket exposes it: flat, because the
/// CLI and MCP render it and never need the document's nesting.
struct LocalAPIProfileSummary: Codable, Equatable {
    let id: String
    let name: String
    /// `personal` or `team`. A string rather than an enum so an older client can still read a
    /// kind it has never heard of.
    let kind: String
    let pinnedViewIDs: [String]
    /// `nil` when this profile has no roster this build could produce. Never `0` for that case:
    /// an unavailable roster and an empty one are different facts (§4.2's "0 is the lie").
    let memberCount: Int?
    /// `nil` when the file carries no timestamp (migrated from a `views.json` that had no mtime).
    /// Never a sentinel: §5.5 forbids re-inventing 1970 in the output layer, and an epoch here
    /// would be indistinguishable from a profile genuinely created in 1970.
    let createdAt: Date?
    let updatedAt: Date?
}

/// Phase 2. Answered by `profiles_list`; also the value `profile_use` returns.
struct LocalAPIProfilesPayload: Codable, Equatable {
    /// The file's `FNV1a` hash, taken from the same locked read as everything else in this
    /// payload. A caller that had to compute it separately could pair a document with a
    /// revision that does not describe it.
    let revision: UInt64
    /// A newer build wrote the file: every write entry refuses until the user resolves it.
    let isReadOnly: Bool
    let activeProfileID: String
    let profiles: [LocalAPIProfileSummary]
}

/// Phase 2. `team_load` and `team_bottlenecks` share one envelope while the aggregator's fields
/// settle; the rendered text is the app's own, like `digest`, so numbers and thresholds cannot
/// drift between the app and a rebuild elsewhere.
struct LocalAPITeamPayload: Codable, Equatable {
    let profileID: String
    let revision: UInt64
    let markdown: String
}

struct LocalAPIResponse: Codable, Equatable {
    let schemaVersion: Int
    let ok: Bool
    let snapshot: LocalSnapshot?
    let pullRequest: LocalPRSnapshot?
    let reviewImport: LocalReviewImportResult?
    // Saved Views F. Additive: a command fills exactly one of these, and the others stay absent
    // from the JSON, which is what keeps every older command byte-identical.
    let views: SavedViewListPayload?
    let viewQuery: SavedViewAPIViewQuery?
    let milestone: SavedViewAPIMilestone?
    let search: SavedViewAPISearch?
    /// Markdown rendered by the app from untruncated, filtered view data. The CLI and MCP print
    /// it as-is: rebuilding the input elsewhere loses merge times, progress and true totals.
    let digest: SavedViewAPIDigest?
    /// Phase 2. Same additive rule as the Saved Views payloads above.
    let profiles: LocalAPIProfilesPayload?
    let team: LocalAPITeamPayload?
    /// Phase 3 (#52). The exported package, as text: the caller writes the bytes it was given
    /// rather than re-serialising a document, which is the only way "what was exported" and "what
    /// imports back" stay the same thing.
    let package: String?
    /// The id the import actually landed on, after any collision suffix.
    let importedProfileID: String?
    /// `profile_apply` only: whether the package differs from the profile already on disk. A
    /// dry run reports it without writing; a write with `changed == false` did not touch the file.
    let changed: Bool?
    let error: LocalAPIErrorPayload?

    static func success(
        snapshot: LocalSnapshot? = nil,
        pullRequest: LocalPRSnapshot? = nil,
        reviewImport: LocalReviewImportResult? = nil,
        views: SavedViewListPayload? = nil,
        viewQuery: SavedViewAPIViewQuery? = nil,
        milestone: SavedViewAPIMilestone? = nil,
        search: SavedViewAPISearch? = nil,
        digest: SavedViewAPIDigest? = nil,
        profiles: LocalAPIProfilesPayload? = nil,
        team: LocalAPITeamPayload? = nil,
        package: String? = nil,
        importedProfileID: String? = nil,
        changed: Bool? = nil
    ) -> LocalAPIResponse {
        LocalAPIResponse(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            ok: true,
            snapshot: snapshot,
            pullRequest: pullRequest,
            reviewImport: reviewImport,
            views: views,
            viewQuery: viewQuery,
            milestone: milestone,
            search: search,
            digest: digest,
            profiles: profiles,
            team: team,
            package: package,
            importedProfileID: importedProfileID,
            changed: changed,
            error: nil
        )
    }

    static func failure(
        code: LocalAPIErrorCode,
        message: String,
        details: LocalAPIErrorDetails? = nil
    ) -> LocalAPIResponse {
        LocalAPIResponse(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            ok: false,
            snapshot: nil,
            pullRequest: nil,
            reviewImport: nil,
            views: nil,
            viewQuery: nil,
            milestone: nil,
            search: nil,
            digest: nil,
            profiles: nil,
            team: nil,
            package: nil,
            importedProfileID: nil,
            changed: nil,
            error: LocalAPIErrorPayload(code: code.rawValue, message: message, details: details)
        )
    }

    /// The success-payload invariant, in one place so a test can assert it for every command.
    var nonNilPayloadCount: Int {
        [snapshot != nil, pullRequest != nil, reviewImport != nil,
         views != nil, viewQuery != nil, milestone != nil, search != nil,
         digest != nil, profiles != nil, team != nil, package != nil].filter { $0 }.count
    }
}

struct SavedViewListPayload: Codable, Equatable {
    let views: [SavedViewAPISummary]
}

/// Answers the Saved Views commands. The handler owns routing and error shape; the provider owns
/// the data, so a test can drive a command and read a real answer.
typealias SavedViewsProvider = (LocalAPIRequest, LocalAPICommand) -> LocalAPIResponse

/// Phase 2. One entry point for all four profile/team commands: the app owns the store and the
/// aggregator, so routing them through a single closure keeps this file free of both.
typealias ProfilesProvider = (LocalAPIRequest, LocalAPICommand) -> LocalAPIResponse

enum LocalAPIHandler {
    static func response(
        for request: LocalAPIRequest,
        snapshotProvider: () -> LocalSnapshot,
        reviewImporter: ((String, Int, LocalReviewImportPayload) throws -> LocalReviewImportResult)? = nil,
        savedViewsProvider: SavedViewsProvider? = nil,
        profilesProvider: ProfilesProvider? = nil,
        // §5.2: a read that names a profile must answer about *that* profile, so an id this file
        // does not have is refused rather than silently answered from the active one. The app
        // passes one lock-guarded lookup; a build without profiles keeps the global answer.
        profileExists: ((String) -> Bool)? = nil
    ) -> LocalAPIResponse {
        guard let command = LocalAPICommand(rawValue: request.command) else {
            return .failure(
                code: .unsupportedCommand,
                message: "Unsupported command: \(request.command)"
            )
        }

        switch command {
        case .ping:
            return .success()
        case .snapshot:
            if let refusal = profileScopeRefusal(for: request, profileExists: profileExists) {
                return refusal
            }
            return .success(snapshot: snapshotProvider())
        case .pr:
            guard let repository = request.repository?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !repository.isEmpty,
                  let number = request.number else {
                return .failure(
                    code: .invalidRequest,
                    message: "pr command requires 'repository' and 'number'."
                )
            }
            if let refusal = profileScopeRefusal(for: request, profileExists: profileExists) {
                return refusal
            }
            let snapshot = snapshotProvider()
            guard let match = findPullRequest(in: snapshot, repository: repository, number: number) else {
                return .failure(
                    code: .notFound,
                    message: "No PR found for \(repository)#\(number)."
                )
            }
            return .success(pullRequest: match)
        case .viewsList, .viewQuery, .milestoneSummary, .prsSearch, .viewDigest:
            // The Saved Views commands need live views and per-view evaluation. When this
            // build cannot provide them, say so structurally instead of answering with a shape
            // that looks successful and empty.
            guard let savedViewsProvider else {
                return .failure(
                    code: .dataUnavailable,
                    message: "Saved Views are not available in this build."
                )
            }
            return savedViewsProvider(request, command)
        case .profilesList, .profileUse, .profileCreate, .profileUpdate, .profileImport,
             .profileExport, .profileApply, .teamLoad, .teamBottlenecks:
            // Phase 2. Same stance as Saved Views: when this build cannot answer, say so
            // structurally instead of returning a shape that looks successful and empty.
            guard let profilesProvider else {
                return .failure(
                    code: .dataUnavailable,
                    message: "Profiles are not available in this build."
                )
            }
            return profilesProvider(request, command)
        case .importReview:
            guard let repository = request.repository?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !repository.isEmpty,
                  let number = request.number,
                  number > 0,
                  let review = request.review else {
                return .failure(
                    code: .invalidRequest,
                    message: "import_review command requires 'repository', a positive 'number', and 'review'."
                )
            }
            guard let reviewImporter else {
                return .failure(
                    code: .internalError,
                    message: "Review import is not available."
                )
            }
            do {
                let result = try reviewImporter(repository, number, review)
                return .success(reviewImport: result)
            } catch let error as LocalReviewImportError {
                return .failure(code: .invalidRequest, message: error.message)
            } catch {
                return .failure(
                    code: .internalError,
                    message: "Failed to import review: \(error.localizedDescription)"
                )
            }
        }
    }

    /// The profile check a §5.2 read owes before it answers: no id means the active profile, an
    /// empty id is a malformed request, and an id the file does not hold is not found. The lookup
    /// is one call so the check and the answer describe the same read.
    private static func profileScopeRefusal(
        for request: LocalAPIRequest,
        profileExists: ((String) -> Bool)?
    ) -> LocalAPIResponse? {
        guard let raw = request.profileID else { return nil }
        let profileID = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profileID.isEmpty else {
            return .failure(code: .invalidRequest, message: "profileID must not be empty.")
        }
        guard let profileExists else { return nil }
        guard profileExists(profileID) else {
            return .failure(code: .profileNotFound, message: "No profile with id '\(profileID)'.")
        }
        return nil
    }

    static func findPullRequest(
        in snapshot: LocalSnapshot,
        repository: String,
        number: Int
    ) -> LocalPRSnapshot? {
        let sections = [
            snapshot.pullRequests.authored,
            snapshot.pullRequests.reviewRequests,
            snapshot.pullRequests.mentioned,
            snapshot.pullRequests.directMentions,
            snapshot.pullRequests.mergedLast24h
        ]
        for section in sections {
            if let match = section.first(where: {
                $0.repository.caseInsensitiveCompare(repository) == .orderedSame &&
                $0.number == number
            }) {
                return match
            }
        }
        return nil
    }
}

enum LocalAPIJSON {
    static func encode<T: Encodable>(_ value: T, prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}

enum LocalSocketPath {
    static let environmentVariable = "GHPR_SOCKET_PATH"

    static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/ghpr", isDirectory: true)
    }

    static func defaultPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        defaultDirectory(home: home).appendingPathComponent("cli.sock").path
    }

    static func resolvedPath(environment: [String: String]) -> String {
        guard let override = environment[environmentVariable],
              !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return defaultPath()
        }
        return override
    }
}

struct LocalSnapshot: Codable, Equatable {
    let schemaVersion: Int
    let generatedAt: Date
    let app: LocalAppSnapshot
    let auth: LocalAuthSnapshot
    let refresh: LocalRefreshSnapshot
    let rateLimit: LocalRateLimitSnapshot
    let summary: LocalSummarySnapshot
    let pullRequests: LocalPRSectionsSnapshot
}

struct LocalAppSnapshot: Codable, Equatable {
    let version: String
    let build: String
    let bundleIdentifier: String
}

struct LocalAuthSnapshot: Codable, Equatable {
    let isAuthenticated: Bool
    let username: String?
    let method: String?
}

struct LocalRefreshSnapshot: Codable, Equatable {
    let status: String
    let isLoading: Bool
    let lastUpdated: Date
    let error: String?
}

struct LocalRateLimitSnapshot: Codable, Equatable {
    let limit: Int
    let remaining: Int
    let resetAt: Date
    let isLow: Bool
}

struct LocalSummarySnapshot: Codable, Equatable {
    let authored: Int
    let reviewRequests: Int
    let mentioned: Int
    let directMentions: Int
    let mergedLast24h: Int
    let totalUnresolved: Int
    let authoredUnresolved: Int
    let readyToMerge: Int
    let changesRequested: Int
    let ciFailing: Int
    let ciRunning: Int
    let waitingForMyReview: Int
}

struct LocalPRSectionsSnapshot: Codable, Equatable {
    let authored: [LocalPRSnapshot]
    let reviewRequests: [LocalPRSnapshot]
    let mentioned: [LocalPRSnapshot]
    let directMentions: [LocalPRSnapshot]
    let mergedLast24h: [LocalPRSnapshot]
}

enum LocalPRSection: String, Codable, CaseIterable {
    case authored
    case review
    case mentioned
    case directMentions
    case merged
}

struct LocalPRSnapshot: Codable, Equatable {
    let id: Int
    let section: LocalPRSection
    let repository: String
    let number: Int
    let title: String
    let author: String
    let url: String
    let state: String
    let isDraft: Bool
    let isPinned: Bool
    let hasBaseConflicts: Bool
    let unresolvedCount: Int
    let ciStatus: String?
    let checkSuccessCount: Int
    let checkFailureCount: Int
    let checkPendingCount: Int
    let ciIsRunning: Bool
    let approvalCount: Int
    let changesRequestedCount: Int?
    let myReviewStatus: String?
    let jiraTicket: String?
    /// The pull request's milestone title, when this round read one.
    ///
    /// `nil` alone cannot be read: it is both "this pull request has no milestone" and "this
    /// snapshot was written before the field existed". `milestoneKnown` holds that difference —
    /// `true` means the collection answered the question, `nil` means the file predates it.
    var milestoneTitle: String? = nil
    var milestoneKnown: Bool? = nil
    let ciWorkflows: [LocalCIWorkflowSnapshot]?
    let updatedAt: Date
    let mergedAt: Date?
}

struct LocalCIWorkflowSnapshot: Codable, Equatable {
    let name: String
    let isWorkflow: Bool
    let successCount: Int
    let failureCount: Int
    let pendingCount: Int
}

import Foundation

/// One open milestone as GitHub reports it.
///
/// The number travels with the title because it is the only stable identity a milestone has: a
/// suggestion picked from this list can hand the editor both facts instead of making the person's
/// click look like a typed title and then reading it back as a number.
struct OpenMilestone: Equatable {
    var title: String
    var number: Int
}

/// What one of the Settings fields could not be refreshed from.
///
/// Carries a sentence a person can read, and reports it as `localizedDescription` too: the pages
/// concatenate that into their own sentence, and a generic "operation couldn't be completed" would
/// say nothing about which read failed.
struct InputDirectoryFailure: Error, Equatable, LocalizedError {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

/// The three GitHub directory reads the Settings fields can ask for, remembered per account.
///
/// This is deliberately not a source of truth about anything a view saves: every field stays free
/// text, and every answer here only ever *extends* the list under a field. Two consequences follow,
/// and both are load-bearing:
///
/// - A failure changes nothing. The last good answer for this account is kept (that is what the
///   person just searched through a second ago), and the field keeps accepting anything typed.
/// - An answer is only committed for the account it was asked for. Switching accounts bumps a
///   generation as soon as the next read begins, and a late answer from the account the person
///   left is dropped instead of appearing under the account they are on now.
///
/// The cache lives for the session. Nothing here is written to disk: a restarted app simply asks
/// again, and no directory content outlives the token that was allowed to read it.
///
/// Driven from the main actor — the Settings pages and the model's own tasks — so its state is read
/// and written on one thread; the reads it awaits happen elsewhere, which is why an answer is only
/// committed after `isCurrent` says the account and the generation still match.
final class InputDirectory {
    /// The requests. Nil means this build cannot read directories, and the fields stay plain text.
    struct Readers {
        var organizations: () async throws -> [String]
        var teams: (_ organization: String) async throws -> [String]
        var milestones: (_ repository: String) async throws -> [OpenMilestone]
    }

    /// Everything remembered for one account.
    struct Snapshot: Equatable {
        /// Organizations the account belongs to, once read.
        var organizations: [String] = []
        var organizationsLoaded = false
        /// Team slugs per lowercased organization.
        var teams: [String: [String]] = [:]
        /// Open milestones per lowercased `owner/name`.
        var milestones: [String: [OpenMilestone]] = [:]
    }

    private let readers: Readers?
    /// The account the fields currently belong to. Read on every request so a switch is noticed
    /// without anybody having to remember to tell this object.
    private let scope: () -> String
    private(set) var currentScope: String
    private var generation = 0
    private var snapshots: [String: Snapshot] = [:]

    init(readers: Readers?, scope: @escaping () -> String) {
        self.readers = readers
        self.scope = scope
        self.currentScope = scope()
    }

    /// Whether this build can read anything at all.
    var isAvailable: Bool { readers != nil }

    /// The account the fields belong to, read live rather than from the last request. A page that
    /// is already open can switch accounts without asking anything, so this is the only value a
    /// cached answer may be shown against.
    var liveScope: String { scope() }

    /// What is already known for the account the fields belong to **now**.
    ///
    /// Deliberately keyed by `scope()` and not by `currentScope`: the latter only moves when a
    /// request begins, so a page that switched accounts and has not read anything yet would keep
    /// showing the previous account's directories. After a switch this answers empty until the new
    /// account's own read arrives, which is also what makes the page ask for that read.
    var current: Snapshot {
        snapshots[scope()] ?? Snapshot()
    }

    func organizations() async -> Result<[String], InputDirectoryFailure> {
        guard let readers else { return .failure(InputDirectoryFailure("This build cannot read GitHub organizations.")) }
        let request = begin()
        do {
            let names = try await readers.organizations()
            let answer = Self.trimmed(names)
            guard isCurrent(request) else { return .failure(InputDirectoryFailure("The GitHub account changed while reading organizations.")) }
            var snapshot = snapshots[request.scope] ?? Snapshot()
            snapshot.organizations = answer
            snapshot.organizationsLoaded = true
            snapshots[request.scope] = snapshot
            return .success(answer)
        } catch {
            return .failure(InputDirectoryFailure(error.localizedDescription))
        }
    }

    func teams(in organization: String) async -> Result<[String], InputDirectoryFailure> {
        guard let readers else { return .failure(InputDirectoryFailure("This build cannot read GitHub teams.")) }
        let owner = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return .failure(InputDirectoryFailure("Choose an organization first.")) }
        let request = begin()
        do {
            let slugs = try await readers.teams(owner)
            let answer = Self.trimmed(slugs)
            guard isCurrent(request) else { return .failure(InputDirectoryFailure("The GitHub account changed while reading teams.")) }
            var snapshot = snapshots[request.scope] ?? Snapshot()
            snapshot.teams[owner.lowercased()] = answer
            snapshots[request.scope] = snapshot
            return .success(answer)
        } catch {
            return .failure(InputDirectoryFailure(error.localizedDescription))
        }
    }

    func openMilestones(in repository: String) async -> Result<[OpenMilestone], InputDirectoryFailure> {
        guard let readers else { return .failure(InputDirectoryFailure("This build cannot read GitHub milestones.")) }
        let repo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard repo.split(separator: "/").count == 2 else {
            return .failure(InputDirectoryFailure("Enter the repository as owner/name first."))
        }
        let request = begin()
        do {
            let answer = try await readers.milestones(repo)
            guard isCurrent(request) else { return .failure(InputDirectoryFailure("The GitHub account changed while reading milestones.")) }
            var snapshot = snapshots[request.scope] ?? Snapshot()
            snapshot.milestones[repo.lowercased()] = answer
            snapshots[request.scope] = snapshot
            return .success(answer)
        } catch {
            return .failure(InputDirectoryFailure(error.localizedDescription))
        }
    }

    // MARK: - Account generation

    private struct Request {
        var scope: String
        var generation: Int
    }

    /// Starts one request for whichever account the fields belong to now. A different account
    /// starts a new generation, which is what makes every answer still in flight land nowhere.
    private func begin() -> Request {
        let scope = self.scope()
        if scope != currentScope {
            currentScope = scope
            generation += 1
        }
        return Request(scope: scope, generation: generation)
    }

    /// Whether an answer still belongs to the account the fields hold now. Checked immediately
    /// before the answer is committed, not when it arrives at the UI.
    private func isCurrent(_ request: Request) -> Bool {
        generation == request.generation
            && currentScope == request.scope
            && scope() == request.scope
    }

    /// Trimmed, de-duplicated case-insensitively, first spelling kept: GitHub can answer `SampleOrg` in
    /// one page and `sampleorg` in another, and a list showing both is a list of two things that are one.
    static func trimmed(_ values: [String]) -> [String] {
        CandidateMatching.deduplicated(values)
    }
}

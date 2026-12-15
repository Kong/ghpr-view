import Foundation

/// Keeps `teamContext.githubTeam` honest: decides whether a roster is due for a fetch, records the
/// answer, and records a failure without disturbing what the cache already knows.
///
/// Deliberately split into a decision and two writes, with no networking in any of them. The fetch
/// lives with whoever already talks to GitHub; this type only says *whether* to fetch and how to
/// record what came back. That keeps the socket path free of network calls, and lets the 24h window
/// be tested against a fixed clock instead of a real one.
enum TeamMemberSync {

    /// What a caller should do next for one profile.
    enum Plan: Equatable {
        /// A fetch is due; ask for this team.
        case fetch(org: String, slug: String)
        /// Nothing is due: no remote roster configured, the cache is inside its window, or a
        /// recent failure is still inside its backoff.
        case upToDate
    }

    /// The window is measured from the cache's own `lastSyncedAt`, so a file copied between
    /// machines keeps its age instead of looking new. A recent failure also counts as "not due":
    /// without that, a team whose fetch is failing would be fetched again on every refresh, and
    /// nothing would ever settle.
    static func isDue(_ cache: GitHubTeamCache?, now: Date) -> Bool {
        guard let cache else { return true }
        if let failure = cache.lastFailure,
           now.timeIntervalSince(failure.at) < ResolvedMembers.cacheWindow {
            return false
        }
        guard let lastSyncedAt = cache.lastSyncedAt else { return true }
        return now.timeIntervalSince(lastSyncedAt) >= ResolvedMembers.cacheWindow
    }

    /// Reads one profile from the store and decides. A profile without a remote roster is
    /// `upToDate`, not `fetch`: hand-written members are never overwritten by a sync.
    static func plan(store: ProfileStore, profileID: String, now: Date) -> Plan {
        let snapshot = store.snapshot()
        guard let profile = snapshot.document.profiles.first(where: { $0.id == profileID }),
              let context = profile.teamContext else {
            return .upToDate
        }
        // `.manual` means "these people, full stop". Only a source that includes the remote
        // roster has anything to sync.
        guard context.memberSource == .githubTeam || context.memberSource == .hybrid else {
            return .upToDate
        }
        guard let cache = context.githubTeam, !cache.org.isEmpty, !cache.slug.isEmpty else {
            // A remote source with no team to ask for is a configuration gap, not a fetch to run.
            return .upToDate
        }
        return isDue(cache, now: now) ? .fetch(org: cache.org, slug: cache.slug) : .upToDate
    }

    enum RecordResult: Equatable {
        /// The roster was written, at this revision.
        ///
        /// The revision comes from the write transaction itself, never from a read of the file
        /// afterwards: another writer can land between the two, and a caller that adopted such a
        /// read would take someone else's change as its own baseline. (`mutate` returns the
        /// snapshot built from the bytes it wrote, under the same lock it wrote them with.)
        case written(revision: UInt64)
        /// The roster, its timestamp and the absence of a failure were already exactly this;
        /// nothing was written.
        case unchanged
        /// The file moved under us, or the profile now points at a different team. The answer is
        /// not ours to write, so the caller must not report success.
        case superseded

        /// The revision this write produced, when it produced one. The page adopts exactly this and
        /// never a revision it read for itself: a read after the write can already carry somebody
        /// else's change, and adopting it would take their roster as this page's baseline.
        var writtenRevision: UInt64? {
            if case .written(let revision) = self { return revision }
            return nil
        }
    }

    /// Records a fetched roster.
    ///
    /// An empty answer is refused and belongs in `recordFailure` instead: "the team has nobody"
    /// must not be inferred from a fetch that returned nothing, because the last successful roster
    /// and its timestamp are kept and the failure is what the resolver reads.
    ///
    /// The cache's org and slug are checked against the ones this fetch was for: a profile whose
    /// team configuration changed while the request was in flight must not receive an answer about
    /// the team it no longer points at.
    ///
    /// `expectedRevision` and `expectedActiveProfileID` pin the answer to the file and page that
    /// asked for it. With them set there is no retry: a file that has moved means the person was
    /// editing something else while the read was out, and their later state wins over this answer.
    /// Without them the caller is a background refresh that has no page to protect, and it keeps
    /// the one CAS retry that lets an answer race an unrelated write.
    @discardableResult
    static func record(
        logins: [String],
        org: String,
        slug: String,
        at date: Date,
        store: ProfileStore,
        profileID: String,
        expectedRevision: UInt64? = nil,
        expectedActiveProfileID: String? = nil
    ) throws -> RecordResult {
        let cleaned = logins
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { throw RecordError.emptyRoster }

        for _ in 0..<(expectedRevision == nil ? 2 : 1) {
            let snapshot = store.snapshot()
            if let expectedRevision, snapshot.revision != expectedRevision { return .superseded }
            if let expectedActiveProfileID, snapshot.activeProfileID != expectedActiveProfileID {
                return .superseded
            }
            var document = snapshot.document
            guard let index = document.profiles.firstIndex(where: { $0.id == profileID }),
                  var context = document.profiles[index].teamContext else {
                return .superseded
            }
            let previous = context.githubTeam
            guard previous?.org == org, previous?.slug == slug else { return .superseded }
            // A success clears the failure marker: that is what "the next success clears it" means.
            let next = GitHubTeamCache(
                org: org,
                slug: slug,
                lastSyncedAt: date,
                logins: cleaned,
                lastFailure: nil
            )
            if previous?.logins == cleaned,
               previous?.lastSyncedAt == date,
               previous?.lastFailure == nil {
                return .unchanged
            }
            context.githubTeam = next
            document.profiles[index].teamContext = context
            do {
                let written = try store.applyProfiles(document, expectedRevision: snapshot.revision)
                return Self.recorded(written, writing: document, from: snapshot.revision)
            } catch let error as ProfilesStoreError {
                // A revision conflict is the one failure worth one more look; anything else is the
                // caller's answer.
                guard case .revisionConflict = error else { throw error }
            }
        }
        return .superseded
    }

    /// Records that a fetch failed, without touching the roster or its timestamp: what the cache
    /// knows stays true, and the failure is what makes the parse fall back to the hand-written
    /// roster or to "unavailable" instead of showing stale people as current.
    ///
    /// This is also where an empty answer goes: an empty roster from a fetch is a failure to get a
    /// roster, not evidence that the team has nobody.
    @discardableResult
    static func recordFailure(
        reason: String,
        org: String,
        slug: String,
        at date: Date,
        store: ProfileStore,
        profileID: String,
        expectedRevision: UInt64? = nil,
        expectedActiveProfileID: String? = nil
    ) throws -> RecordResult {
        for _ in 0..<(expectedRevision == nil ? 2 : 1) {
            let snapshot = store.snapshot()
            if let expectedRevision, snapshot.revision != expectedRevision { return .superseded }
            if let expectedActiveProfileID, snapshot.activeProfileID != expectedActiveProfileID {
                return .superseded
            }
            var document = snapshot.document
            guard let index = document.profiles.firstIndex(where: { $0.id == profileID }),
                  var context = document.profiles[index].teamContext,
                  var cache = context.githubTeam else {
                return .superseded
            }
            // The profile now points at a different team than the one that failed.
            guard cache.org == org, cache.slug == slug else { return .superseded }
            if let existing = cache.lastFailure, existing.reason == reason, existing.at == date {
                return .unchanged
            }
            cache.lastFailure = TeamSyncFailure(reason: reason, at: date)
            context.githubTeam = cache
            document.profiles[index].teamContext = context
            do {
                let written = try store.applyProfiles(document, expectedRevision: snapshot.revision)
                return Self.recorded(written, writing: document, from: snapshot.revision)
            } catch let error as ProfilesStoreError {
                guard case .revisionConflict = error else { throw error }
            }
        }
        return .superseded
    }

    /// The answer both writers give: the revision of the transaction that just ran.
    ///
    /// One helper, because the two call sites must never disagree about what "written" means. The
    /// store either wrote these bytes — its returned revision is theirs — or found the document
    /// already equal and left the file alone, in which case the revision is the one we started
    /// from. Either way the caller may adopt it: both are the file as it stood at the write.
    private static func recorded(
        _ written: ProfilesSnapshot,
        writing document: ProfilesDocument,
        from revision: UInt64
    ) -> RecordResult {
        #if DEBUG
        assert(Self.sameContent(written.document, document) || written.revision == revision,
               "a written roster must carry the document it wrote, or leave the file where it was")
        #endif
        return .written(revision: written.revision)
    }

    #if DEBUG
    /// The store's own idea of equality: the timestamps it stamps are not part of what a write
    /// means, so a document that only gained an `updatedAt` is still the document that was handed in.
    private static func sameContent(_ lhs: ProfilesDocument, _ rhs: ProfilesDocument) -> Bool {
        func withoutTimestamps(_ document: ProfilesDocument) -> ProfilesDocument {
            var copy = document
            for index in copy.profiles.indices {
                copy.profiles[index].createdAt = nil
                copy.profiles[index].updatedAt = nil
            }
            return copy
        }
        return withoutTimestamps(lhs) == withoutTimestamps(rhs)
    }
    #endif

    enum RecordError: Error, Equatable {
        case emptyRoster
    }
}

import Foundation

/// Keeps `teamContext.githubTeam` honest: decides whether a roster is due for a fetch, and records
/// the answer back through the store's compare-and-swap.
///
/// Deliberately split into a decision and a write, with no networking in either. The fetch lives
/// with whoever already talks to GitHub; this type only says *whether* to fetch and how to record
/// what came back. That keeps the socket path free of network calls, and lets the 24h window be
/// tested against a fixed clock instead of a real one.
enum TeamMemberSync {

    /// What a caller should do next for one profile.
    enum Plan: Equatable {
        /// A fetch is due; ask for this team.
        case fetch(org: String, slug: String)
        /// Nothing is due: no remote roster configured, or the cache is inside its window.
        case upToDate
    }

    /// The window is measured from the cache's own `lastSyncedAt`, so a file copied between
    /// machines keeps its age instead of looking new.
    static func isDue(_ cache: GitHubTeamCache?, now: Date) -> Bool {
        guard let cache, let lastSyncedAt = cache.lastSyncedAt else { return true }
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
        case written
        /// The roster and its timestamp were already exactly this; nothing was written.
        case unchanged
        /// The file moved under us. The answer is still good — the next pass retries — but it was
        /// not written, so the caller must not report success.
        case superseded
    }

    /// Records a fetched roster, including an empty one.
    ///
    /// An empty answer is an answer: the team has nobody. Recording it is what lets §2.3's
    /// "unavailable, not zero people" state be reached at all, and what makes the pass converge —
    /// refusing it would leave the last non-empty roster on screen looking merely old while every
    /// refresh fetches and is refused again, forever.
    ///
    /// A fetch that *fails* is the different case, and it never reaches here: the caller catches it
    /// and leaves the cache alone, so a network hiccup cannot erase the people the cache knows
    /// about. The 24h window then decides when to try again.
    @discardableResult
    static func record(
        logins: [String],
        org: String,
        slug: String,
        at date: Date,
        store: ProfileStore,
        profileID: String
    ) throws -> RecordResult {
        let cleaned = logins
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for _ in 0..<2 {
            let snapshot = store.snapshot()
            var document = snapshot.document
            guard let index = document.profiles.firstIndex(where: { $0.id == profileID }),
                  var context = document.profiles[index].teamContext else {
                return .superseded
            }
            let previous = context.githubTeam
            let next = GitHubTeamCache(org: org, slug: slug, lastSyncedAt: date, logins: cleaned)
            if previous?.logins == cleaned,
               previous?.lastSyncedAt == date,
               previous?.org == org,
               previous?.slug == slug {
                return .unchanged
            }
            context.githubTeam = next
            document.profiles[index].teamContext = context
            do {
                try store.applyProfiles(document, expectedRevision: snapshot.revision)
                return .written
            } catch let error as ProfilesStoreError {
                // A revision conflict is the one failure worth one more look; anything else is the
                // caller's answer.
                guard case .revisionConflict = error else { throw error }
            }
        }
        return .superseded
    }
}

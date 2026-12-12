import Foundation

// MARK: - Profiles socket service
//
// Contract: v2.10 §5.1–§5.5. One job: turn a socket request into calls on the store and a
// response the CLI and MCP can render. Everything normative — compare-and-swap, the no-write
// switch, the read-only downgrade — stays in `ProfileStore`; a second opinion here is how two
// answers to the same question appear.

enum ProfilesService {

    /// `profiles_list` and `profile_use`. `now` is a parameter rather than a clock read so the
    /// roster decision below is reproducible in a test.
    static func respond(
        to request: LocalAPIRequest,
        command: LocalAPICommand,
        store: ProfileStore,
        now: Date = Date()
    ) -> LocalAPIResponse {
        switch command {
        case .profilesList:
            return .success(profiles: payload(from: store.snapshot(), now: now))

        case .profileUse:
            return use(request, store: store, now: now)

        case .teamLoad, .teamBottlenecks:
            // The aggregator is P2-1's next commit. Answering with an empty summary would claim
            // that no PR is blocked, which is the one claim this contract forbids everywhere.
            return .failure(
                code: .dataUnavailable,
                message: "Team Ops needs the aggregation pass, which this build does not have yet."
            )

        case .ping, .snapshot, .pr, .importReview, .viewsList, .viewQuery, .milestoneSummary,
             .prsSearch, .viewDigest:
            return .failure(
                code: .unsupportedCommand,
                message: "Unsupported command: \(request.command)"
            )
        }
    }

    // MARK: - profile_use

    /// §5.4's three cases, in this order:
    ///   1. the caller's revision is stale ⇒ conflict, even if the profile is already active;
    ///   2. same revision and already active ⇒ ok, nothing written;
    ///   3. same revision and different ⇒ write, and report the new revision.
    ///
    /// An absent revision means "guard against whatever the file holds right now": the read and
    /// the write still go through the store's single lock, so this is not a read-then-write race.
    private static func use(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        now: Date
    ) -> LocalAPIResponse {
        let revision = request.expectedRevision ?? store.snapshot().revision
        do {
            let snapshot = try store.use(profileID: request.profileID ?? "", expectedRevision: revision)
            return .success(profiles: payload(from: snapshot, now: now))
        } catch {
            return failure(for: error)
        }
    }

    // MARK: - Mapping

    static func payload(from snapshot: ProfilesSnapshot, now: Date) -> LocalAPIProfilesPayload {
        LocalAPIProfilesPayload(
            revision: snapshot.revision,
            isReadOnly: snapshot.isReadOnly,
            activeProfileID: snapshot.document.activeProfileID,
            profiles: snapshot.document.profiles.map { profile in
                LocalAPIProfileSummary(
                    id: profile.id,
                    name: profile.name,
                    kind: profile.kind.rawValue,
                    // Pinned is a display choice on the view, and the order the person set is the
                    // order the app shows: mapping keeps it, sorting would silently reorder it.
                    pinnedViewIDs: profile.views.filter { $0.display.pinned }.map(\.id),
                    memberCount: memberCount(of: profile, now: now),
                    createdAt: profile.createdAt,
                    updatedAt: profile.updatedAt
                )
            }
        )
    }

    /// `nil` means "this profile's roster could not be produced", never `0`: an unavailable
    /// roster and an empty one are different facts, and only the second may print a count.
    private static func memberCount(of profile: Profile, now: Date) -> Int? {
        guard let context = profile.teamContext else { return nil }
        // A list never fetches: the answer describes the roster as this build currently knows it.
        let resolved = resolveTeamMembers(context, sync: .notAttempted, now: now)
        return resolved.isUnavailable ? nil : resolved.members.count
    }

    // MARK: - Errors

    /// One place where a store error becomes a protocol code, so the CLI's exit code and the MCP
    /// hint both key off the same string.
    private static func failure(for error: Error) -> LocalAPIResponse {
        guard let storeError = error as? ProfilesStoreError else {
            return .failure(code: .internalError, message: error.localizedDescription)
        }
        switch storeError {
        case .unknownProfile(let id):
            return .failure(code: .profileNotFound, message: "No profile with id '\(id)'.")
        case .revisionConflict(let expected, let actual):
            // `revision` is the value that actually exists, so a caller can retry once with it
            // instead of re-reading the file and widening the window the lock closes.
            return .failure(
                code: .profileRevisionConflict,
                message: "The profiles file changed: expected revision \(expected), found \(actual).",
                details: LocalAPIErrorDetails(
                    viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil,
                    revision: actual
                )
            )
        case .readOnly:
            return .failure(
                code: .profileReadOnly,
                message: "Profiles were written by a newer build, so this build only reads them."
            )
        case .invalidProfile(let violations), .importRejected(let violations):
            return .failure(code: .profileInvalid, message: describe(violations))
        case .builtinNotDeletable(let id):
            return .failure(
                code: .profileInvalid,
                message: "The built-in profile '\(id)' cannot be removed."
            )
        case .fileUnreadable:
            return .failure(
                code: .dataUnavailable,
                message: "The profiles file could not be read."
            )
        case .lockUnavailable(let reason):
            return .failure(
                code: .dataUnavailable,
                message: "The profiles file is busy: \(reason)"
            )
        case .encodingFailed:
            return .failure(
                code: .internalError,
                message: "The profiles document could not be encoded."
            )
        }
    }

    /// The violations are typed, not sentences: the app has to say which profile and what is
    /// wrong, and a caller has to read it without the app's UI in front of them.
    static func describe(_ violations: [ProfileViolation]) -> String {
        violations.map { violation in
            switch violation {
            case .noProfiles:
                return "the file must contain at least one profile"
            case .invalidIdentifier(let id):
                return "'\(id)' is not a valid profile id"
            case .invalidName(let id):
                return "'\(id)' has a name outside 1-48 characters"
            case .duplicateIdentifier(let id):
                return "'\(id)' appears more than once"
            case .tooManyPinnedViews(let id, let count):
                return "'\(id)' pins \(count) views; at most 3 can be pinned"
            case .personalProfileHasTeamContext(let id):
                return "'\(id)' is a personal profile with a team roster"
            case .teamProfileMissingContext(let id):
                return "'\(id)' is a team profile without a roster"
            case .manualRosterIsEmpty(let id):
                return "'\(id)' has an empty hand-written roster"
            case .tooManyMembers(let id, let count):
                return "'\(id)' names \(count) members, which is above the limit"
            case .duplicateMember(let id):
                return "'\(id)' lists the same member twice"
            case .unknownActiveProfile(let id):
                return "the active profile '\(id)' is not in the file"
            }
        }.joined(separator: "; ")
    }
}

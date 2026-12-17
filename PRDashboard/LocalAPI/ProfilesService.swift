import Foundation

// MARK: - Profiles socket service
//
// Contract: v2.10 §5.1–§5.5. One job: turn a socket request into calls on the store and a
// response the CLI and MCP can render. Everything normative — compare-and-swap, the no-write
// switch, the read-only downgrade — stays in `ProfileStore`; a second opinion here is how two
// answers to the same question appear.

enum ProfilesService {

    /// The PR facts a team report can describe, plus whether the pass that produced them read the
    /// whole open set. The two travel together because they are one observation: a separate
    /// "complete?" read could answer about a different pass than the PRs it accompanies.
    ///
    /// An empty array alone cannot distinguish "this team has no open PRs" from "nothing has been
    /// collected yet". The first supports a report of zeros; the second must not be turned into
    /// one, because "blocked 0" reads as good news.
    struct TeamOpsCollection: Equatable, Sendable {
        var pullRequests: [PRSnapshot]
        var openSetComplete: Bool

        init(pullRequests: [PRSnapshot], openSetComplete: Bool) {
            self.pullRequests = pullRequests
            self.openSetComplete = openSetComplete
        }
    }

    /// `profiles_list` and `profile_use`. `now` is a parameter rather than a clock read so the
    /// roster decision below is reproducible in a test.
    static func respond(
        to request: LocalAPIRequest,
        command: LocalAPICommand,
        store: ProfileStore,
        prs: () -> TeamOpsCollection,
        calendar: Calendar = .current,
        now: Date = Date(),
        // Called with the new active profile after a `profile_use` that actually changed it.
        // The app connects this to the shared activation entry, so a switch made over the socket
        // re-arms the refresh gate exactly like a switch made in the UI (Jonathan 4e062668,
        // KongPilot 23521d75). A same-ID no-op does not fire: it must keep the generation.
        onProfileSwitched: (String) -> Void = { _ in },
        // Called with the committed snapshot after a create, edit or import. Those commands change
        // the profile list without switching profiles, so the panel has to adopt the document the
        // store just wrote — otherwise the pills keep showing the list and accent from before the
        // write until the next switch.
        onProfilesWritten: (ProfilesSnapshot) -> Void = { _ in }
    ) -> LocalAPIResponse {
        switch command {
        case .profilesList:
            return .success(profiles: payload(from: store.snapshot(), now: now))

        case .profileUse:
            return use(request, store: store, now: now, onProfileSwitched: onProfileSwitched)

        case .profileCreate:
            return create(request, store: store, now: now, onWritten: onProfilesWritten)

        case .profileUpdate:
            return update(request, store: store, now: now, onWritten: onProfilesWritten)

        case .profileImport:
            return importPackage(request, store: store, now: now, onWritten: onProfilesWritten)

        case .profileApply:
            return apply(request, store: store, now: now, onWritten: onProfilesWritten)

        case .profileExport:
            return export(request, store: store)

        case .teamLoad, .teamBottlenecks:
            return team(request, store: store, collection: prs(), calendar: calendar, now: now)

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
        now: Date,
        onProfileSwitched: (String) -> Void
    ) -> LocalAPIResponse {
        // A write must be prepared against a revision the caller actually read (§5.4). Filling it
        // in here would look like a compare-and-swap while removing the "did anything change
        // since I looked?" question entirely — the caller would always write over whatever the
        // file holds at request time.
        guard let revision = request.expectedRevision else {
            return .failure(
                code: .invalidRequest,
                message: "profile_use requires expectedRevision: read profiles_list first, then switch."
            )
        }
        guard let profileID = request.profileID else {
            return .failure(code: .invalidRequest, message: "profile_use requires profileID.")
        }
        let wasActive = store.snapshot().activeProfileID
        do {
            let snapshot = try store.use(profileID: profileID, expectedRevision: revision)
            if wasActive != snapshot.activeProfileID {
                onProfileSwitched(snapshot.activeProfileID)
            }
            return .success(profiles: payload(from: snapshot, now: now))
        } catch {
            return failure(for: error)
        }
    }

    // MARK: - profile_create / profile_update

    /// A draft the request could not produce: a malformed field, not a store refusal. Keeping it an
    /// error type lets the two builders below read as `Result` without inventing a second protocol.
    private struct InvalidDraft: Error {
        let message: String
    }

    /// The draft a create carries. Building it here — not in the CLI — is what lets the Settings
    /// form and the CLI share one set of rules: both send fields, the service builds the same
    /// `ProfileDraft`, and the store decides.
    private static func creationDraft(
        from request: LocalAPIRequest,
        id: String
    ) -> Result<ProfileDraft, InvalidDraft> {
        guard let name = request.profileName else {
            return .failure(InvalidDraft(message: "\(request.command) requires profileName."))
        }
        var kind = ProfileKind.personal
        if let raw = request.profileKind {
            guard let parsed = ProfileKind(rawValue: raw) else {
                return .failure(
                    InvalidDraft(message: "profileKind must be 'personal' or 'team', not '\(raw)'.")
                )
            }
            kind = parsed
        }
        var mode = NotificationMode.normal
        if let raw = request.profileNotificationMode {
            guard let parsed = NotificationMode(rawValue: raw) else {
                return .failure(
                    InvalidDraft(
                        message: "notification mode must be 'normal' or 'focus_mute', not '\(raw)'."
                    )
                )
            }
            mode = parsed
        }
        return .success(
            ProfileDraft(
                id: id,
                name: name,
                kind: kind,
                icon: request.profileIcon,
                accent: request.profileAccent,
                notificationMode: mode,
                members: request.profileMembers ?? []
            )
        )
    }

    /// The draft an edit carries. A field the caller did not send keeps the value the profile
    /// already has: an edit that only changes the accent must not blank the name, and a caller
    /// that sends nothing but the revision should not silently clear anything.
    private static func editDraft(
        from request: LocalAPIRequest,
        current: Profile
    ) -> Result<ProfileDraft, InvalidDraft> {
        var mode = current.notificationMode
        if let raw = request.profileNotificationMode {
            guard let parsed = NotificationMode(rawValue: raw) else {
                return .failure(
                    InvalidDraft(
                        message: "notification mode must be 'normal' or 'focus_mute', not '\(raw)'."
                    )
                )
            }
            mode = parsed
        }
        return .success(
            ProfileDraft(
                id: current.id,
                name: request.profileName ?? current.name,
                kind: current.kind,
                icon: request.profileIcon ?? current.icon,
                accent: request.profileAccent ?? current.accent,
                notificationMode: mode
            )
        )
    }

    private static func create(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        now: Date,
        onWritten: (ProfilesSnapshot) -> Void
    ) -> LocalAPIResponse {
        guard let revision = request.expectedRevision else {
            return .failure(
                code: .invalidRequest,
                message: "profile_create requires expectedRevision: read profiles_list first."
            )
        }
        guard let id = request.profileID else {
            return .failure(code: .invalidRequest, message: "profile_create requires profileID.")
        }
        switch creationDraft(from: request, id: id) {
        case .failure(let error):
            return .failure(code: .invalidRequest, message: error.message)
        case .success(let draft):
            do {
                let snapshot = try store.createProfile(draft, expectedRevision: revision)
                onWritten(snapshot)
                return .success(profiles: payload(from: snapshot, now: now))
            } catch {
                return failure(for: error)
            }
        }
    }

    private static func update(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        now: Date,
        onWritten: (ProfilesSnapshot) -> Void
    ) -> LocalAPIResponse {
        guard let revision = request.expectedRevision else {
            return .failure(
                code: .invalidRequest,
                message: "profile_update requires expectedRevision: the revision the draft was read from."
            )
        }
        guard let id = request.profileID else {
            return .failure(code: .invalidRequest, message: "profile_update requires profileID.")
        }
        // An edit keeps the profile's identity, so the id in the draft is the one being edited: a
        // caller cannot rename a profile by sending a different `profileID`. The read below only
        // fills fields the caller left out; the write still compares against `expectedRevision`,
        // so a file that moved in between is a conflict, not a silent merge.
        guard let current = store.snapshot().document.profile(id: id) else {
            return .failure(code: .profileNotFound, message: "No profile with id '\(id)'.")
        }
        switch editDraft(from: request, current: current) {
        case .failure(let error):
            return .failure(code: .invalidRequest, message: error.message)
        case .success(let draft):
            do {
                let snapshot = try store.updateProfile(
                    id: id, draft: draft, expectedRevision: revision
                )
                onWritten(snapshot)
                return .success(profiles: payload(from: snapshot, now: now))
            } catch {
                return failure(for: error)
            }
        }
    }

    // MARK: - profile_import / profile_export

    /// Import is the store's existing whole-package path: a new profile only, the version guard,
    /// never the personal defaults, `.focusMute` and no badge contribution until asked. The
    /// service only hands it bytes.
    private static func importPackage(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        now: Date,
        onWritten: (ProfilesSnapshot) -> Void
    ) -> LocalAPIResponse {
        guard let text = request.package else {
            return .failure(code: .invalidRequest, message: "profile_import requires package.")
        }
        guard let data = text.data(using: .utf8) else {
            return .failure(code: .invalidRequest, message: "package is not valid UTF-8.")
        }
        do {
            // `--revision N` pins the import to the document the caller read: a stale pin is a
            // conflict before a profile is added, and the file, bytes and callbacks are untouched.
            // An absent revision keeps the old append-only behaviour.
            let (snapshot, importedID, _) = try store.importProfile(
                data,
                expectedRevision: request.expectedRevision
            )
            onWritten(snapshot)
            return .success(
                profiles: payload(from: snapshot, now: now),
                importedProfileID: importedID
            )
        } catch {
            return failure(for: error)
        }
    }

    /// Whole-profile edit from an exported package. The revision is mandatory: an agent applies
    /// a configuration it showed the person, and that preview belongs to one revision. `dryRun`
    /// runs the same lock and validation and reports `changed` without writing or calling
    /// `onProfilesWritten`; a write that changed nothing does not call it either.
    private static func apply(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        now: Date,
        onWritten: (ProfilesSnapshot) -> Void
    ) -> LocalAPIResponse {
        guard let revision = request.expectedRevision else {
            return .failure(
                code: .invalidRequest,
                message: "profile_apply requires expectedRevision: read the current revision first."
            )
        }
        guard let id = request.profileID else {
            return .failure(code: .invalidRequest, message: "profile_apply requires profileID.")
        }
        guard let text = request.package else {
            return .failure(code: .invalidRequest, message: "profile_apply requires package.")
        }
        guard let data = text.data(using: .utf8) else {
            return .failure(code: .invalidRequest, message: "package is not valid UTF-8.")
        }
        let dryRun = request.dryRun ?? false
        do {
            let (snapshot, changed) = try store.applyProfile(
                data, id: id, expectedRevision: revision, dryRun: dryRun
            )
            if changed && !dryRun {
                onWritten(snapshot)
            }
            return .success(
                profiles: payload(from: snapshot, now: now),
                changed: changed
            )
        } catch {
            return failure(for: error)
        }
    }

    /// Export hands back the package text untouched. Re-encoding the profile here would be a
    /// second writer of the format, and the file a person receives would stop being the store's.
    private static func export(_ request: LocalAPIRequest, store: ProfileStore) -> LocalAPIResponse {
        guard let id = request.profileID else {
            return .failure(code: .invalidRequest, message: "profile_export requires profileID.")
        }
        do {
            let data = try store.exportPackage(profileID: id)
            return .success(package: String(decoding: data, as: UTF8.self))
        } catch {
            return failure(for: error)
        }
    }

    // MARK: - Team Ops

    /// `team_load` and `team_bottlenecks` answer with the same report: one is the cards and the
    /// review load, the other the bottleneck matrix, and both live in one aggregation pass. Two
    /// passes could describe two different moments.
    private static func team(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        collection: TeamOpsCollection,
        calendar: Calendar,
        now: Date
    ) -> LocalAPIResponse {
        let snapshot = store.snapshot()
        guard let profile = resolveProfile(request.profileID, in: snapshot) else {
            return .failure(
                code: .profileNotFound,
                message: "No profile with id '\(request.profileID ?? "")'."
            )
        }
        // A personal profile has no roster at all. Answering with an empty team would read as
        // "nobody is working on this", so it is reported as what it is: nothing to report on.
        guard let teamContext = profile.teamContext else {
            return .failure(
                code: .dataUnavailable,
                message: "Profile '\(profile.id)' has no team roster, so Team Ops has nothing to report."
            )
        }
        // A pass that did not read the whole open set cannot say how many PRs are active, blocked
        // or ready: an empty array there is "not collected", not "none". Refuse the report rather
        // than let the aggregator turn it into zeros.
        guard collection.openSetComplete else {
            return .failure(
                code: .dataUnavailable,
                message: "No complete open-PR collection has finished for profile '\(profile.id)' yet, so Team Ops cannot report counts."
            )
        }
        let prs = collection.pullRequests
        let input = TeamOpsInput(
            profileID: profile.id,
            teamContext: teamContext,
            allPRs: prs,
            // The guard above refuses a pass that did not collect the whole open set, so by here it
            // is complete: an empty `prs` means "this team has nothing open", not "not collected".
            openSetComplete: true,
            // A socket read carries no filter: every PR in the pass is in scope, and saying
            // "all of them" is the only honest reading of an absent filter.
            visiblePRIDs: Set(prs.map(PRKey.init)),
            // There is no filter to be unknown here: the guard above refuses a pass that did not
            // collect the whole open set, so this set is exactly what the pass saw.
            visibleMembershipKnown: true,
            rules: profile.defaultBlockerRules,
            // No fetch runs on this path: a list must not spend the person's network budget. What
            // it reports is what the cache's last write left behind, so a recorded failure makes
            // the roster degrade here exactly as it does on the panel.
            syncOutcome: TeamSyncOutcome.derive(
                lastFailure: teamContext.githubTeam?.lastFailure,
                lastSyncedAt: teamContext.githubTeam?.lastSyncedAt
            ),
            now: now,
            calendar: calendar
        )
        let summary = TeamOpsAggregator.summary(input)
        return .success(
            team: LocalAPITeamPayload(
                profileID: profile.id,
                revision: snapshot.revision,
                markdown: TeamOpsRenderer.markdown(summary)
            )
        )
    }

    // MARK: - Profile scope for the read commands

    /// Which profile a read was about: the named one, else the active one. `nil` when a caller
    /// named a profile this file does not have — the read must then fail rather than fall back,
    /// because falling back would answer about a different person's setup.
    static func scope(for request: LocalAPIRequest, in snapshot: ProfilesSnapshot) -> Profile? {
        resolveProfile(request.profileID, in: snapshot)
    }

    /// The view list a read should be answered from. One implementation for the window and the
    /// socket: two would let `views_list` describe a different set than the panel next to it.
    /// A refusal travels as a value, not an `Error`: `LocalAPIResponse` is already the answer a
    /// caller has to render, and wrapping it in an error type would add a conversion nobody needs.
    enum ScopedViews {
        /// The catalog **and** the defaults it must be evaluated under. Both come from the one
        /// profile this read is about — the named one, else the active one — so a request that
        /// names a profile cannot be judged by the active profile's rules.
        case views([SavedViewDefinition], rules: BlockerRules, teamContext: TeamContext?)
        case refused(LocalAPIResponse)
    }

    static func scopedViews(_ request: LocalAPIRequest, store: ProfileStore) -> ScopedViews {
        let snapshot = store.snapshot()
        guard let profile = scope(for: request, in: snapshot) else {
            return .refused(
                .failure(
                    code: .profileNotFound,
                    message: "No profile with id '\(request.profileID ?? "")'."
                )
            )
        }
        return .views(profile.views, rules: profile.defaultBlockerRules, teamContext: profile.teamContext)
    }

    private static func resolveProfile(
        _ profileID: String?,
        in snapshot: ProfilesSnapshot
    ) -> Profile? {
        if let profileID {
            return snapshot.document.profile(id: profileID)
        }
        return snapshot.document.resolvedActiveProfile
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
        // A list never fetches: the answer describes the roster as this build currently knows it,
        // including a failure the last write recorded.
        let resolved = resolveTeamMembers(
            context,
            sync: TeamSyncOutcome.derive(
                lastFailure: context.githubTeam?.lastFailure,
                lastSyncedAt: context.githubTeam?.lastSyncedAt
            ),
            now: now
        )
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
            case .duplicateName(let name):
                return "another profile is already called '\(name)'"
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
            case .unreadablePackage:
                return "the profile package could not be read"
            case .unsupportedPackageVersion(let found):
                return "the profile package is schema \(found), newer than this build supports"
            case .cannotImportOverDefaultProfile:
                return "the default personal profile cannot be imported"
            case .identityMismatch(let target, let package):
                return "the package is for '\(package)', not '\(target)'"
            case .kindIsIdentity(let id, let current, let package):
                return "'\(id)' is \(current.rawValue); apply cannot change it to \(package.rawValue)"
            }
        }.joined(separator: "; ")
    }

    /// The same violations for the settings window: follows the system language, while `describe`
    /// stays plain English for the command line and API replies.
    static func localizedDescription(_ violations: [ProfileViolation]) -> String {
        violations.map { violation in
            switch violation {
            case .noProfiles:
                return String(localized: "the file must contain at least one profile")
            case .invalidIdentifier(let id):
                return String(localized: "'\(id)' is not a valid profile id")
            case .invalidName(let id):
                return String(localized: "'\(id)' has a name outside 1-48 characters")
            case .duplicateIdentifier(let id):
                return String(localized: "'\(id)' appears more than once")
            case .duplicateName(let name):
                return String(localized: "another profile is already called '\(name)'")
            case .tooManyPinnedViews(let id, let count):
                return String(localized: "'\(id)' pins \(count) views; at most 3 can be pinned")
            case .personalProfileHasTeamContext(let id):
                return String(localized: "'\(id)' is a personal profile with a team roster")
            case .teamProfileMissingContext(let id):
                return String(localized: "'\(id)' is a team profile without a roster")
            case .manualRosterIsEmpty(let id):
                return String(localized: "'\(id)' has an empty hand-written roster")
            case .tooManyMembers(let id, let count):
                return String(localized: "'\(id)' names \(count) members, which is above the limit")
            case .duplicateMember(let id):
                return String(localized: "'\(id)' lists the same member twice")
            case .unknownActiveProfile(let id):
                return String(localized: "the active profile '\(id)' is not in the file")
            case .unreadablePackage:
                return String(localized: "the profile package could not be read")
            case .unsupportedPackageVersion(let found):
                return String(localized: "the profile package is schema \(found), newer than this build supports")
            case .cannotImportOverDefaultProfile:
                return String(localized: "the default personal profile cannot be imported")
            case .identityMismatch(let target, let package):
                return String(localized: "the package is for '\(package)', not '\(target)'")
            case .kindIsIdentity(let id, let current, let package):
                return String(localized: "'\(id)' is \(current.rawValue); apply cannot change it to \(package.rawValue)")
            }
        }.joined(separator: "; ")
    }
}

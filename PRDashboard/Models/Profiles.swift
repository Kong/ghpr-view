import Foundation

// MARK: - Profile
//
// A profile is a whole personal context: its own view list, its own badge policy, its own
// blocker rules and — for team profiles — its own member roster. Phase 2 keeps every one of
// them in one file, so switching a profile never rewrites the views a person curated.
//
// The shape here is the on-disk shape (§2.3 of the Phase 2 contract), not a view model: the
// store owns `createdAt` / `updatedAt` (see `ProfilesCodec`), and nothing in this file reads a
// clock, an environment or a file.

// MARK: Inactive behaviour

/// What a non-active profile is allowed to do. Every default is the quiet option: a profile
/// somebody is not looking at must not spend battery, ring or count badges unless the person
/// asked for it explicitly.
enum InactivePolling: String, Codable, Sendable, CaseIterable {
    case suspend
    case `continue`
}

enum InactiveBadge: String, Codable, Sendable, CaseIterable {
    case exclude
    case include
}

enum InactiveNotifications: String, Codable, Sendable, CaseIterable {
    case mute
    case allow
}

struct InactiveBehavior: Equatable, Codable, Sendable {
    var polling: InactivePolling = .suspend
    var badge: InactiveBadge = .exclude
    var notifications: InactiveNotifications = .mute

    init(
        polling: InactivePolling = .suspend,
        badge: InactiveBadge = .exclude,
        notifications: InactiveNotifications = .mute
    ) {
        self.polling = polling
        self.badge = badge
        self.notifications = notifications
    }

    static let quiet = InactiveBehavior()
}

// MARK: Team context

enum MemberSource: String, Codable, Sendable, CaseIterable {
    case manual
    case githubTeam = "github_team"
    case hybrid
}

/// One hand-written roster entry. Only the person editing Settings changes these.
struct TeamMemberEntry: Equatable, Codable, Sendable {
    var login: String

    init(login: String) {
        self.login = login
    }
}

/// Local preferences about a person. **Not membership**: a sync never deletes an override, so
/// someone who leaves the team and comes back keeps their SLA. The contract keeps membership
/// and preference apart on purpose — merging them is what made v2.9 count departed people
/// forever.
struct MemberOverride: Equatable, Codable, Sendable {
    var displayName: String?
    var slaHours: Int?

    init(displayName: String? = nil, slaHours: Int? = nil) {
        self.displayName = displayName
        self.slaHours = slaHours
    }
}

/// What went wrong the last time a roster was fetched. Kept beside the roster it failed to
/// replace, so a failed sync is a fact in the file rather than a memory of a process: the roster
/// and its timestamp stay as they were, the failure is recorded, and the next success clears it.
struct TeamSyncFailure: Equatable, Codable, Sendable {
    var reason: String
    var at: Date

    init(reason: String, at: Date) {
        self.reason = reason
        self.at = at
    }
}

/// The remote roster as last fetched. A successful sync **replaces** `logins` wholesale:
/// someone who left the team stops being counted. `lastSyncedAt` is what decides whether a
/// fetch is due — not a timer.
struct GitHubTeamCache: Equatable, Codable, Sendable {
    var org: String
    var slug: String
    var lastSyncedAt: Date?
    var logins: [String]
    /// Set when the last fetch failed; cleared by the next success. Nil means "no failure since
    /// the last successful sync".
    var lastFailure: TeamSyncFailure?

    init(
        org: String,
        slug: String,
        lastSyncedAt: Date? = nil,
        logins: [String] = [],
        lastFailure: TeamSyncFailure? = nil
    ) {
        self.org = org
        self.slug = slug
        self.lastSyncedAt = lastSyncedAt
        self.logins = logins
        self.lastFailure = lastFailure
    }
}

struct LoadThresholds: Equatable, Codable, Sendable {
    var overdueReviewHours: Int = 24
    var busyOpenReviews: Int = 5

    init(overdueReviewHours: Int = 24, busyOpenReviews: Int = 5) {
        self.overdueReviewHours = overdueReviewHours
        self.busyOpenReviews = busyOpenReviews
    }
}

struct TeamContext: Equatable, Codable, Sendable {
    var memberSource: MemberSource
    /// Hand-written roster. May be **empty** for a team-role profile whose members come from
    /// the sync — that is a valid configuration, not an error (§2.3 / errata E9).
    var members: [TeamMemberEntry]
    var memberOverrides: [String: MemberOverride]
    var githubTeam: GitHubTeamCache?
    var loadThresholds: LoadThresholds
    var ciCommonCauseThreshold: Int
    var nudgeTemplate: String

    init(
        memberSource: MemberSource,
        members: [TeamMemberEntry] = [],
        memberOverrides: [String: MemberOverride] = [:],
        githubTeam: GitHubTeamCache? = nil,
        loadThresholds: LoadThresholds = LoadThresholds(),
        ciCommonCauseThreshold: Int = 3,
        nudgeTemplate: String = "hi @{login}, could you take a look at {repo}#{number}?"
    ) {
        self.memberSource = memberSource
        self.members = members
        self.memberOverrides = memberOverrides
        self.githubTeam = githubTeam
        self.loadThresholds = loadThresholds
        self.ciCommonCauseThreshold = ciCommonCauseThreshold
        self.nudgeTemplate = nudgeTemplate
    }
}

// MARK: Profile

struct Profile: Equatable, Codable, Sendable {
    /// Same shape as a view id: lower-case, no spaces, stable across imports.
    static let idPattern = "^[a-z0-9][a-z0-9-_]{1,63}$"
    /// The total length the identifier pattern above permits: one required leading character plus at
    /// most 63 more. Collision suffixes (`-imported`, `-imported-3`, …) must leave room within this,
    /// or the generated id fails `isValidIdentifier` and the whole import is rejected.
    static let maxIdentifierLength = 64
    static let nameLengthRange = 1...48
    static let maxPinnedViews = 3

    var id: String
    var name: String
    var kind: ProfileKind
    var icon: String?
    var accent: String?
    var views: [SavedViewDefinition]
    var badgePolicy: BadgePolicy?
    var defaultBlockerRules: BlockerRules
    var notificationMode: NotificationMode
    var inactiveBehavior: InactiveBehavior
    var teamContext: TeamContext?
    /// Store-owned. `nil` means "the moment is unknown", never "the epoch": see §2.6.
    var createdAt: Date?
    var updatedAt: Date?

    init(
        id: String,
        name: String,
        kind: ProfileKind,
        icon: String? = nil,
        accent: String? = nil,
        views: [SavedViewDefinition] = [],
        badgePolicy: BadgePolicy? = nil,
        defaultBlockerRules: BlockerRules = BlockerRules(),
        notificationMode: NotificationMode = .normal,
        inactiveBehavior: InactiveBehavior = .quiet,
        teamContext: TeamContext? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.icon = icon
        self.accent = accent
        self.views = views
        self.badgePolicy = badgePolicy
        self.defaultBlockerRules = defaultBlockerRules
        self.notificationMode = notificationMode
        self.inactiveBehavior = inactiveBehavior
        self.teamContext = teamContext
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var isValidIdentifier: Bool {
        id.range(of: Self.idPattern, options: .regularExpression) != nil
    }

    var isValidName: Bool {
        name.count >= Self.nameLengthRange.lowerBound
            && name.count <= Self.nameLengthRange.upperBound
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
    }

    /// One profile owns at most three pinned views; the Row 2 slots and ⌘1–⌘3 read the same
    /// source (`display.pinned`), so an over-pinned profile is rejected rather than trimmed
    /// silently.
    var pinnedViewCount: Int { views.filter(\.display.pinned).count }
}

// MARK: Document

struct ProfilesDocument: Equatable, Codable, Sendable {
    static let currentVersion = 2
    static let defaultProfileID = "personal-default"
    /// The stored name of the built-in personal profile. Profile names are data, not UI copy:
    /// they stay English regardless of the system language, and the person can rename it.
    static let defaultProfileName = "Personal Daily"
    static let fileName = "profiles.json"

    var schemaVersion: Int
    var activeProfileID: String
    /// Array order **is** the UI order. Timestamps never reorder anything (they may be `nil`),
    /// so drag-to-reorder is just an array edit.
    var profiles: [Profile]

    init(
        schemaVersion: Int = ProfilesDocument.currentVersion,
        activeProfileID: String = ProfilesDocument.defaultProfileID,
        profiles: [Profile] = []
    ) {
        self.schemaVersion = schemaVersion
        self.activeProfileID = activeProfileID
        self.profiles = profiles
    }

    func profile(id: String) -> Profile? {
        profiles.first { $0.id == id }
    }

    /// The active profile, or the first one when `activeProfileID` points at something that no
    /// longer exists. Never `nil` for a non-empty document: a stale id must not blank the app.
    var resolvedActiveProfile: Profile? {
        profile(id: activeProfileID) ?? profiles.first
    }
}

// MARK: - Draft

/// The fields a person or a CLI caller supplies when creating or editing a profile.
///
/// This is the shared input of `ProfileStore.createProfile` / `updateProfile`: the Settings form
/// and `ghpr profile create|edit` fill the same value, so the rules about what a profile may be
/// called live in one place instead of being re-typed per surface. It is a plain value — no
/// clock, no file, no store — so the violations below are decidable in a unit test.
struct ProfileDraft: Equatable, Sendable {
    var id: String
    var name: String
    var kind: ProfileKind
    var icon: String?
    var accent: String?
    var notificationMode: NotificationMode
    /// Hand-written roster for a team profile. A `.manual` roster must name somebody (see
    /// `ProfileStore`'s `manualRosterIsEmpty`), so creating a team profile needs at least one.
    var members: [String]
    /// The views a new profile is created with when the form has applied a preset. Nil means the
    /// form left views alone, so creation starts from the same built-in set as before.
    var views: [SavedViewDefinition]?

    init(
        id: String,
        name: String,
        kind: ProfileKind,
        icon: String? = nil,
        accent: String? = nil,
        notificationMode: NotificationMode = .normal,
        members: [String] = [],
        views: [SavedViewDefinition]? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.icon = icon
        self.accent = accent
        self.notificationMode = notificationMode
        self.members = members
        self.views = views
    }

    var isValidIdentifier: Bool {
        id.range(of: Profile.idPattern, options: .regularExpression) != nil
    }

    var isValidName: Bool {
        name.count >= Profile.nameLengthRange.lowerBound
            && name.count <= Profile.nameLengthRange.upperBound
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
    }

    /// What stops this draft being added to `profiles`: the identifier is part of the answer here
    /// because the profile does not exist yet.
    func creationViolations(against profiles: [Profile]) -> [ProfileViolation] {
        var violations: [ProfileViolation] = []
        if !isValidIdentifier { violations.append(.invalidIdentifier(id)) }
        if !isValidName { violations.append(.invalidName(id)) }
        if profiles.contains(where: { $0.id == id }) {
            violations.append(.duplicateIdentifier(id))
        }
        if profiles.contains(where: { $0.name == name }) {
            violations.append(.duplicateName(name))
        }
        return violations
    }

    /// What stops this draft editing an existing profile. The id is not checked: an edit keeps
    /// the id it already has, and only the fields a draft owns are compared.
    ///
    /// Two exemptions, both about files that were valid before this edit:
    /// - the profile being edited is never its own collision, so a form can hand in the whole list
    ///   it is showing. That profile is `current.id`, not `draft.id`: the store finds the row by
    ///   the id it was asked to edit, and a draft carrying somebody else's id must not exempt that
    ///   other row — renaming `one` to `two`'s name has to be a collision;
    /// - a name that did not change is not checked at all. Profiles written before names were
    ///   kept apart may legitimately share one, and changing an accent must not be refused because
    ///   of a name the person is not touching.
    func editViolations(against profiles: [Profile], current: Profile? = nil) -> [ProfileViolation] {
        var violations: [ProfileViolation] = []
        // The profile the violation is about is the one being edited, so its id names the message.
        let targetID = current?.id ?? id
        if !isValidName { violations.append(.invalidName(targetID)) }
        let nameChanged = current.map { $0.name != name } ?? true
        if nameChanged, profiles.contains(where: { $0.id != targetID && $0.name == name }) {
            violations.append(.duplicateName(name))
        }
        return violations
    }

    /// The profile this draft describes. A new profile starts from the same built-in view set the
    /// first run's personal profile gets — `profile.views` is what the reading paths consult, so an
    /// empty list would leave Mentions and the other built-in entries unreachable. A team profile
    /// gets a hand-written roster holding `members`, which is the only roster a creation can supply.
    func makeProfile() -> Profile {
        Profile(
            id: id,
            name: name,
            kind: kind,
            icon: icon,
            accent: accent,
            views: BuiltinViews.normalized(views ?? []),
            notificationMode: notificationMode,
            teamContext: kind == .team
                ? TeamContext(memberSource: .manual, members: members.map(TeamMemberEntry.init))
                : nil
        )
    }
}

struct ProfileCreationConfiguration: Equatable, Sendable {
    var id: String
    var name: String
    var kind: ProfileKind
    var icon: String?
    var accent: String?
    var views: [SavedViewDefinition]
    var badgePolicy: BadgePolicy?
    var defaultBlockerRules: BlockerRules
    var notificationMode: NotificationMode
    var inactiveBehavior: InactiveBehavior
    var teamContext: TeamContext?

    init(
        id: String,
        name: String,
        kind: ProfileKind,
        icon: String? = nil,
        accent: String? = nil,
        views: [SavedViewDefinition] = [],
        badgePolicy: BadgePolicy? = nil,
        defaultBlockerRules: BlockerRules = BlockerRules(),
        notificationMode: NotificationMode = .normal,
        inactiveBehavior: InactiveBehavior = .quiet,
        teamContext: TeamContext? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.icon = icon
        self.accent = accent
        self.views = views
        self.badgePolicy = badgePolicy
        self.defaultBlockerRules = defaultBlockerRules
        self.notificationMode = notificationMode
        self.inactiveBehavior = inactiveBehavior
        self.teamContext = teamContext
    }

    func makeProfile() -> Profile {
        Profile(
            id: id,
            name: name,
            kind: kind,
            icon: icon,
            accent: accent,
            views: BuiltinViews.normalized(views),
            badgePolicy: badgePolicy,
            defaultBlockerRules: defaultBlockerRules,
            notificationMode: notificationMode,
            inactiveBehavior: inactiveBehavior,
            teamContext: teamContext
        )
    }
}

struct ProfileBasics: Equatable, Sendable {
    var name: String
    var icon: String?
    var accent: String?
    var notificationMode: NotificationMode
}

struct TeamDraft: Equatable, Sendable {
    var context: TeamContext

    init(context: TeamContext) {
        self.context = context
    }
}

struct ProfileAdvancedDraft: Equatable, Sendable {
    var badgePolicy: BadgePolicy?
    var inactiveBehavior: InactiveBehavior
    var defaultBlockerRules: BlockerRules
}

struct ProfileEditDraft: Equatable, Sendable {
    let profileID: String
    var basics: ProfileBasics
    var team: TeamDraft?
    var views: [SavedViewDefinition]
    var advanced: ProfileAdvancedDraft
    let baseRevision: UInt64
}

enum ProfileEditSection: String, CaseIterable, Sendable {
    case basics
    case team
    case views
    case advanced
}

enum ProfileEditDirty: Equatable, Sendable {
    case clean
    case dirty(Set<ProfileEditSection>)
}

enum BlockerRulesPreset: String, CaseIterable, Sendable {
    case relaxed
    case standard
    case releaseWatch
}

struct ProfileEditOutcome: Equatable, Sendable {
    let written: ProfilesSnapshot
    let before: UInt64
    let after: UInt64
}

enum ProfileEditTransaction {
    static func draft(for profile: Profile, revision: UInt64) -> ProfileEditDraft {
        ProfileEditDraft(
            profileID: profile.id,
            basics: ProfileBasics(
                name: profile.name,
                icon: profile.icon,
                accent: profile.accent,
                notificationMode: profile.notificationMode
            ),
            team: profile.teamContext.map(TeamDraft.init(context:)),
            views: profile.views,
            advanced: ProfileAdvancedDraft(
                badgePolicy: profile.badgePolicy,
                inactiveBehavior: profile.inactiveBehavior,
                defaultBlockerRules: profile.defaultBlockerRules
            ),
            baseRevision: revision
        )
    }

    static func dirty(_ draft: ProfileEditDraft, against committed: Profile) -> ProfileEditDirty {
        var sections = Set<ProfileEditSection>()
        if draft.basics != ProfileBasics(
            name: committed.name,
            icon: committed.icon,
            accent: committed.accent,
            notificationMode: committed.notificationMode
        ) {
            sections.insert(.basics)
        }
        if draft.team?.context != committed.teamContext {
            sections.insert(.team)
        }
        if draft.views != committed.views {
            sections.insert(.views)
        }
        if draft.advanced != ProfileAdvancedDraft(
            badgePolicy: committed.badgePolicy,
            inactiveBehavior: committed.inactiveBehavior,
            defaultBlockerRules: committed.defaultBlockerRules
        ) {
            sections.insert(.advanced)
        }
        return sections.isEmpty ? .clean : .dirty(sections)
    }

    static func rules(for preset: BlockerRulesPreset, current: BlockerRules) -> BlockerRules {
        var rules = current
        switch preset {
        case .relaxed:
            rules.staleHours = 48
            rules.unassignedReviewHours = 48
        case .standard:
            rules.staleHours = 24
            rules.unassignedReviewHours = 24
        case .releaseWatch:
            rules.staleHours = 12
            rules.unassignedReviewHours = 12
        }
        return rules
    }

    static func document(
        applying draft: ProfileEditDraft,
        to current: ProfilesDocument
    ) throws -> ProfilesDocument {
        guard let index = current.profiles.firstIndex(where: { $0.id == draft.profileID }) else {
            throw ProfilesStoreError.unknownProfile(draft.profileID)
        }
        let committed = current.profiles[index]
        let basicDraft = ProfileDraft(
            id: committed.id,
            name: draft.basics.name,
            kind: committed.kind
        )
        let violations = basicDraft.editViolations(against: current.profiles, current: committed)
        guard violations.isEmpty else {
            throw ProfilesStoreError.invalidProfile(violations)
        }

        var next = current
        var updated = committed
        updated.name = draft.basics.name
        updated.icon = draft.basics.icon
        updated.accent = draft.basics.accent
        updated.notificationMode = draft.basics.notificationMode
        updated.teamContext = draft.team?.context
        updated.views = draft.views
        updated.badgePolicy = draft.advanced.badgePolicy
        updated.inactiveBehavior = draft.advanced.inactiveBehavior
        updated.defaultBlockerRules = draft.advanced.defaultBlockerRules
        next.profiles[index] = updated
        return next
    }

    static func save(_ draft: ProfileEditDraft, store: ProfileStore) throws -> ProfileEditOutcome {
        let written = try store.updateProfile(draft)
        return ProfileEditOutcome(written: written, before: draft.baseRevision, after: written.revision)
    }
}

enum ProfilesProblem: Equatable, Sendable {
    case unreadable(backupURL: URL?)
    case unsupportedVersion(found: Int)
}

// MARK: - Member resolution
//
// The roster a view actually uses is the single most ambiguous thing in the contract, because
// three sources overlap: a hand-written list, a remote team cache and local overrides. If each
// surface resolves them itself, Settings and Team Ops will eventually disagree about who is on
// the team. So the precedence lives here, in one pure function (§2.3 four-state table).

enum TeamSyncOutcome: Equatable, Sendable {
    /// No fetch ran in this pass: the 24h window has not elapsed, or nobody asked yet.
    case notAttempted
    case succeeded(at: Date)
    /// An explicit failure or missing permission — the case where the hand-written roster wins
    /// over a stale cache.
    case failed(reason: String)

    /// What a reader should pass to `resolveTeamMembers` for a roster that was last handled by a
    /// *write*, not by this pass. A socket read never fetches, so it reports the cache's own state.
    ///
    /// **Only a recorded failure is forwarded; a recorded success becomes `.notAttempted`.** This
    /// is not an oversight: `resolveTeamMembers`'s `.succeeded` branch answers `stale: false`
    /// without consulting `lastSyncedAt`, so a `.succeeded(at:)` here would present *any* old sync
    /// as freshly synced. Freshness is the timestamp's job, and that check lives in the
    /// `.notAttempted` branch (`cacheFresh`). So a reader says "no fetch ran this pass" and lets
    /// the cache decide; a failure still degrades the roster immediately.
    ///
    /// `lastFailure` and `lastSyncedAt` are both non-nil after an ordinary failure — that is the
    /// design, not a broken record: the failure is recorded beside the roster it did not replace.
    /// Failure therefore wins here, and the "a success must clear the failure" guarantee is
    /// enforced where the write happens (`TeamMemberSync.record`), not by guessing from this pair.
    static func derive(lastFailure: TeamSyncFailure?, lastSyncedAt: Date?) -> TeamSyncOutcome {
        if let lastFailure {
            return .failed(reason: lastFailure.reason)
        }
        return .notAttempted
    }
}

/// A member as the UI needs it: canonical casing, display name and SLA already resolved.
struct TeamMember: Equatable, Sendable {
    var login: String
    var displayName: String?
    var slaHours: Int?

    init(login: String, displayName: String? = nil, slaHours: Int? = nil) {
        self.login = login
        self.displayName = displayName
        self.slaHours = slaHours
    }
}

struct ResolvedMembers: Equatable, Sendable {
    static let cacheWindow: TimeInterval = 24 * 60 * 60

    var members: [TeamMember]
    /// True only when the answer came from an expired cache (state 2).
    var isStale: Bool
    /// True when no roster can be produced at all. **Never reinterpret this as "0 people
    /// working"**: an empty roster and an unavailable roster are different facts, and only the
    /// unavailable one gets the empty state.
    var isUnavailable: Bool
    var diagnostics: [SavedViewsDiagnostic]

    static let unavailable = ResolvedMembers(
        members: [],
        isStale: false,
        isUnavailable: true,
        diagnostics: [SavedViewsDiagnostic("Team roster is unavailable")]
    )

    init(
        members: [TeamMember],
        isStale: Bool = false,
        isUnavailable: Bool = false,
        diagnostics: [SavedViewsDiagnostic] = []
    ) {
        self.members = members
        self.isStale = isStale
        self.isUnavailable = isUnavailable
        self.diagnostics = diagnostics
    }

    var logins: [String] { members.map(\.login) }
}

/// GitHubs logins are case-insensitive, so `Octocat` and `octocat` are one person. Merging by
/// raw string would show them twice and split their load.
private func loginKey(_ login: String) -> String {
    login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

private func applyOverrides(_ logins: [String], context: TeamContext) -> [TeamMember] {
    let byKey = Dictionary(
        context.memberOverrides.map { (loginKey($0.key), $0.value) },
        uniquingKeysWith: { first, _ in first }
    )
    return logins.map { login in
        let override = byKey[loginKey(login)]
        return TeamMember(login: login, displayName: override?.displayName, slaHours: override?.slaHours)
    }
}

/// Union of the hand-written roster and the remote cache, deduped case-insensitively. The
/// remote spelling wins because it is the authority on how the login is written; the hand-written
/// entry is what guarantees the person is not lost when a sync fails.
private func mergedLogins(_ context: TeamContext, remote: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for login in remote + context.members.map(\.login) {
        let key = loginKey(login)
        guard !key.isEmpty, seen.insert(key).inserted else { continue }
        result.append(login)
    }
    return result
}

/// The four-state precedence from §2.3 + errata E8/E9. `sync` is an input rather than something
/// read from the environment so this stays testable and deterministic.
func resolveTeamMembers(
    _ context: TeamContext,
    sync: TeamSyncOutcome,
    now: Date
) -> ResolvedMembers {
    let handWritten = context.members.map(\.login).filter { !loginKey($0).isEmpty }
    let cache = context.githubTeam
    let cacheFresh: Bool
    if let cache, let lastSyncedAt = cache.lastSyncedAt {
        cacheFresh = now.timeIntervalSince(lastSyncedAt) < ResolvedMembers.cacheWindow
    } else {
        cacheFresh = false
    }

    func usingRemote(_ logins: [String], stale: Bool, diagnostics: [SavedViewsDiagnostic]) -> ResolvedMembers {
        guard !logins.isEmpty else {
            // An empty remote roster is not "0 people working": there is nothing to judge load
            // against, so it degrades to the empty state with a diagnostic.
            return ResolvedMembers(
                members: [],
                isUnavailable: true,
                diagnostics: diagnostics + [SavedViewsDiagnostic("Team roster is empty")]
            )
        }
        return ResolvedMembers(
            members: applyOverrides(logins, context: context),
            isStale: stale,
            diagnostics: diagnostics
        )
    }

    func usingHandWritten(_ diagnostics: [SavedViewsDiagnostic]) -> ResolvedMembers {
        guard !handWritten.isEmpty else {
            return ResolvedMembers(
                members: [],
                isUnavailable: true,
                diagnostics: diagnostics + [SavedViewsDiagnostic("Team roster is unavailable")]
            )
        }
        return ResolvedMembers(members: applyOverrides(handWritten, context: context), diagnostics: diagnostics)
    }

    switch context.memberSource {
    case .manual:
        return usingHandWritten([])

    case .githubTeam:
        switch sync {
        case .succeeded:
            // The sync just replaced the cache; use it whether or not it is non-empty.
            return usingRemote(cache?.logins ?? [], stale: false, diagnostics: [])
        case .notAttempted:
            if let cache, !cache.logins.isEmpty {
                if cacheFresh {
                    return usingRemote(cache.logins, stale: false, diagnostics: [])
                }
                return usingRemote(
                    cache.logins,
                    stale: true,
                    diagnostics: [SavedViewsDiagnostic("Team roster is from an expired sync")]
                )
            }
            // No cache at all: the hand-written roster is the only roster.
            return usingHandWritten([SavedViewsDiagnostic("Team roster has never synced")])
        case .failed(let reason):
            // Explicit failure or missing permission: the hand-written roster wins over a stale
            // cache. The cache stays in the file for diagnostics only, never as the roster.
            let kept = cache?.logins.isEmpty == false
                ? [SavedViewsDiagnostic("Team sync failed: \(reason); cached roster kept for diagnostics")]
                : [SavedViewsDiagnostic("Team sync failed: \(reason)")]
            return usingHandWritten(kept)
        }

    case .hybrid:
        switch sync {
        case .succeeded:
            return usingRemote(mergedLogins(context, remote: cache?.logins ?? []), stale: false, diagnostics: [])
        case .notAttempted:
            if let cache, !cache.logins.isEmpty {
                let merged = mergedLogins(context, remote: cache.logins)
                let diagnostics = cacheFresh ? [] : [SavedViewsDiagnostic("Team roster is from an expired sync")]
                return usingRemote(merged, stale: !cacheFresh, diagnostics: diagnostics)
            }
            return usingHandWritten([SavedViewsDiagnostic("Team roster has never synced")])
        case .failed:
            // A hybrid must never lose the hand-written half, so it degrades to that half.
            return usingHandWritten([SavedViewsDiagnostic("Team sync failed; using the hand-written roster")])
        }
    }
}

// MARK: - Team Ops types
//
// The planner window consumes one value and renders four cards, three tables and four buckets.
// The shapes below keep two distinctions the contract calls out, in the type system rather than
// in review notes:
//
// * a count whose sources are incomplete is **not** a number (`CardCount.incomplete`), so the
//   "阻塞 0" lie cannot be constructed;
// * "no samples" is not "0h" (`MedianHours.noSamples`), so a median with nothing behind it
//   renders `—`.

/// A PR's identity. `repo` + `number` is the only stable pair: repository A's #42 and
/// repository B's #42 are different PRs.
struct PRKey: Hashable, Comparable, Sendable {
    var repo: String
    var number: Int

    init(repo: String, number: Int) {
        self.repo = repo
        self.number = number
    }

    init(_ snapshot: PRSnapshot) {
        self.repo = snapshot.repo
        self.number = snapshot.number
    }

    var display: String { "\(repo)#\(number)" }

    static func < (lhs: PRKey, rhs: PRKey) -> Bool {
        lhs.repo == rhs.repo ? lhs.number < rhs.number : lhs.repo < rhs.repo
    }
}

enum CardCount: Equatable, Sendable {
    case value(Int)
    /// A source this card depends on was not collected: show `—`, never `0`.
    case incomplete
    /// The roster or scope itself is unavailable.
    case unavailable

    var number: Int? {
        if case .value(let value) = self { return value }
        return nil
    }
}

enum MedianHours: Equatable, Sendable {
    case hours(Int)
    /// No sample to average: show `—`, never `0h`.
    case noSamples
    case incomplete

    var number: Int? {
        if case .hours(let value) = self { return value }
        return nil
    }
}

struct Cards: Equatable, Sendable {
    var active: CardCount
    var blocked: CardCount
    var readyToMerge: CardCount
    var medianReviewWait: MedianHours

    init(
        active: CardCount = .value(0),
        blocked: CardCount = .value(0),
        readyToMerge: CardCount = .value(0),
        medianReviewWait: MedianHours = .noSamples
    ) {
        self.active = active
        self.blocked = blocked
        self.readyToMerge = readyToMerge
        self.medianReviewWait = medianReviewWait
    }
}

/// One cell of the blocker matrix: a blocker kind against the person it is waiting on.
struct BottleneckRow: Equatable, Sendable {
    var kind: BlockerKind
    var actor: NextActor
    var login: String?
    var prKeys: [PRKey]
    var severityScore: Int

    init(kind: BlockerKind, actor: NextActor, login: String? = nil, prKeys: [PRKey] = [], severityScore: Int = 0) {
        self.kind = kind
        self.actor = actor
        self.login = login
        self.prKeys = prKeys
        self.severityScore = severityScore
    }
}

/// Review load for one member. Counts are always computed over the full set, never the filtered
/// one: recommending "the least busy person" after a filter would recommend someone who is
/// actually swamped.
struct MemberLoad: Equatable, Sendable {
    var login: String
    var displayName: String?
    var openReviews: Int
    var overdueReviews: Int
    var isBusy: Bool
    var isRecommended: Bool
    /// The review sources this row depends on were not collected, so the counts are not known.
    ///
    /// The counts stay `0` because the type has no nil, and every surface must print `—` when this
    /// is true: a screen that says "0 open" about a member whose review requests were never read is
    /// the most convincing lie here, since it reads as "this person is free".
    var isUnknown: Bool
    /// The open count is known but at least one counted request has no determinable start, so the
    /// overdue figure is not. Narrower than `isUnknown`: `open N` is still a fact and is shown;
    /// only `overdue` becomes `—`. `isBusy` and recommendation rest on the open count, so they stay
    /// meaningful.
    var isOverdueUnknown: Bool

    init(
        login: String,
        displayName: String? = nil,
        openReviews: Int = 0,
        overdueReviews: Int = 0,
        isBusy: Bool = false,
        isRecommended: Bool = false,
        isUnknown: Bool = false,
        isOverdueUnknown: Bool = false
    ) {
        self.login = login
        self.displayName = displayName
        self.openReviews = openReviews
        self.overdueReviews = overdueReviews
        self.isBusy = isBusy
        self.isRecommended = isRecommended
        self.isUnknown = isUnknown
        self.isOverdueUnknown = isOverdueUnknown
    }
}

struct CICommonCauseRow: Equatable, Sendable {
    var checkName: String
    var prKeys: [PRKey]

    init(checkName: String, prKeys: [PRKey] = []) {
        self.checkName = checkName
        self.prKeys = prKeys
    }

    var prCount: Int { prKeys.count }
}

/// Fixed order, one PR in exactly one bucket (§4.6).
struct StandupBuckets: Equatable, Sendable {
    var mergedLast24h: [PRKey]
    var readyToMerge: [PRKey]
    var blocked: [PRKey]
    var inReview: [PRKey]
    /// The view's membership was not known, so the four lists are empty **because nothing could be
    /// assigned**, not because the team had nothing in each bucket. Every surface must print `—`
    /// for the counts while this is true: "0 blocked" would read as good news.
    var isUnknown: Bool
    /// Why the three verdict rows cannot be stated, when they cannot. Independent of `isUnknown`:
    /// that one is about the view's membership, this one about a member's evidence. While this is
    /// set the `Merged (24h)` count stays a real number — merging is decided by `state`, not by the
    /// sources listed here.
    var stageUnknownReason: StandupStageUnknownReason?

    init(
        mergedLast24h: [PRKey] = [],
        readyToMerge: [PRKey] = [],
        blocked: [PRKey] = [],
        inReview: [PRKey] = [],
        isUnknown: Bool = false,
        stageUnknownReason: StandupStageUnknownReason? = nil
    ) {
        self.mergedLast24h = mergedLast24h
        self.readyToMerge = readyToMerge
        self.blocked = blocked
        self.inReview = inReview
        self.isUnknown = isUnknown
        self.stageUnknownReason = stageUnknownReason
    }
}

/// The one sentence that explains a blank standup row, shared by the window and the text report so
/// the two cannot drift apart.
enum StandupStageUnknownReason: Equatable, Sendable {
    /// Visible open pull requests whose stage could not be decided this pass. Counted, not inferred:
    /// the snapshot cannot tell "this rotation skipped it" from "the read failed", and both are
    /// simply "not read".
    case verdictSourcesUnread(affectedCount: Int)

    var message: String {
        switch self {
        case .verdictSourcesUnread(let affectedCount):
            let noun = affectedCount == 1 ? "pull request" : "pull requests"
            return "This pass did not read everything it needs to state these counts "
                + "(\(affectedCount) open \(noun) in this view could not be judged), "
                + "so they are unknown rather than zero."
        }
    }
}

/// Which numbers follow the current filter and which are team-wide facts.
struct Scope: Equatable, Sendable {
    var cardsFollowFilter: Bool
    var standupFollowsFilter: Bool
    var reviewLoadIsFullSet: Bool
    var bottlenecksAreFullSet: Bool
    var ciCommonCauseIsFullSet: Bool

    static let teamOps = Scope(
        cardsFollowFilter: true,
        standupFollowsFilter: true,
        reviewLoadIsFullSet: true,
        bottlenecksAreFullSet: true,
        ciCommonCauseIsFullSet: true
    )
}

struct TeamOpsInput: Equatable, Sendable {
    var profileID: String
    var teamContext: TeamContext
    /// Every PR this team profile covers, deduped by `PRKey`.
    var allPRs: [PRSnapshot]
    /// Whether `allPRs` is the **complete** open set for this pass, or merely the empty array a
    /// round carries before the first successful collection finished.
    ///
    /// These are not the same statement: a team profile opened before its first collection has no
    /// PRs yet, and reading that empty array as "the team has nothing open" turns "we have not
    /// looked" into "everybody is free" — zero review load and living recommendations for an
    /// unread collection. The socket service refuses a report unless the pass completed; the
    /// workspace passes this through so the team-wide load can withhold its numbers the same way.
    ///
    /// Deliberately has no default, for the same reason as `visibleMembershipKnown`: a caller that
    /// forgets it would compile and quietly claim the open set is known.
    var openSetComplete: Bool
    /// The filter's hit set. Cards and standup buckets follow it; the tables do not.
    var visiblePRIDs: Set<PRKey>
    /// Whether `visiblePRIDs` is a **fact** about this view, or merely the empty set that an
    /// unread view hands over.
    ///
    /// The two are not the same statement: a view whose membership was never established
    /// (`.notYetEvaluated`, `.loading`, `.failed`, `.membershipUnknown`) has no rows, and reading
    /// that as "this view is empty" turns "we have not looked" into "nothing is blocked" — the
    /// most reassuring lie on the screen. The workspace answers this from
    /// `SavedViewPhase.rowsAreMeaningful` and nowhere else, so the two places cannot drift.
    ///
    /// Deliberately has no default, for the same reason as `syncOutcome`: a caller that forgets it
    /// would compile and quietly claim the filter set is known.
    var visibleMembershipKnown: Bool
    var rules: BlockerRules
    /// What happened to the team-roster sync in this pass. Passed in rather than observed, so the
    /// roster precedence stays a pure function of the input.
    ///
    /// Deliberately has no default. `.notAttempted` is a *statement* ("no sync ran for this
    /// profile"), not the absence of one: with it as the default, a caller that forgot to pass the
    /// outcome still compiled, and every report then claimed the roster had never synced while it
    /// had. A missing value has to be a compile error, because nothing downstream can tell it from
    /// a real "never attempted".
    var syncOutcome: TeamSyncOutcome
    /// Injected: the aggregator never reads a clock.
    var now: Date
    /// Injected: never `Calendar.current`.
    var calendar: Calendar

    init(
        profileID: String,
        teamContext: TeamContext,
        allPRs: [PRSnapshot],
        openSetComplete: Bool,
        visiblePRIDs: Set<PRKey>,
        visibleMembershipKnown: Bool,
        rules: BlockerRules = BlockerRules(),
        syncOutcome: TeamSyncOutcome,
        now: Date,
        calendar: Calendar
    ) {
        self.profileID = profileID
        self.teamContext = teamContext
        self.allPRs = allPRs
        self.openSetComplete = openSetComplete
        self.visiblePRIDs = visiblePRIDs
        self.visibleMembershipKnown = visibleMembershipKnown
        self.rules = rules
        self.syncOutcome = syncOutcome
        self.now = now
        self.calendar = calendar
    }
}

struct TeamOpsSummary: Equatable, Sendable {
    var cards: Cards
    var bottlenecks: [BottleneckRow]
    var reviewLoad: [MemberLoad]
    var ciCommonCause: [CICommonCauseRow]
    var standupBuckets: StandupBuckets
    /// Logins whose per-PR evaluation was skipped because the roster exceeded the cap.
    var degradedMembers: [String]
    var asOf: Date
    /// Sources that were missing across the **full** set; a card depending on one of them must
    /// show `—` rather than a number.
    var incompleteSources: Set<SourceKind>
    var scope: Scope

    init(
        cards: Cards = Cards(),
        bottlenecks: [BottleneckRow] = [],
        reviewLoad: [MemberLoad] = [],
        ciCommonCause: [CICommonCauseRow] = [],
        standupBuckets: StandupBuckets = StandupBuckets(),
        degradedMembers: [String] = [],
        asOf: Date,
        incompleteSources: Set<SourceKind> = [],
        scope: Scope = .teamOps
    ) {
        self.cards = cards
        self.bottlenecks = bottlenecks
        self.reviewLoad = reviewLoad
        self.ciCommonCause = ciCommonCause
        self.standupBuckets = standupBuckets
        self.degradedMembers = degradedMembers
        self.asOf = asOf
        self.incompleteSources = incompleteSources
        self.scope = scope
    }
}

// MARK: - Presentation of numbers that may not have one

/// Display strings for Team Ops numbers.
///
/// `CardCount`/`MedianHours` exist so "the source was incomplete" is a state *without* a number.
/// The views therefore have exactly one way to print them, and it is this: `—` for every state
/// that carries no number. There is deliberately no initializer that turns `.incomplete` into "0",
/// so a card that could not be computed cannot be shown as a confident zero.
enum TeamOpsCardFormat {
    /// Shown for any state that has no number (incomplete source, unavailable, no samples).
    static let placeholder = "—"

    static func text(_ count: CardCount) -> String {
        switch count {
        case .value(let value): return String(value)
        case .incomplete, .unavailable: return placeholder
        }
    }

    static func text(_ median: MedianHours) -> String {
        switch median {
        case .hours(let hours): return "\(hours)h"
        case .noSamples, .incomplete: return placeholder
        }
    }
}

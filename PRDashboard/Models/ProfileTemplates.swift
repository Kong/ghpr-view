import Foundation

// MARK: - One-step profile templates (#74)
//
// Creating a profile used to mean filling a form field by field. A template is the same act with
// four decisions taken care of, so the person only answers what the template genuinely cannot know
// (a name, and for two templates an org or a milestone).
//
// Everything here is a pure function over `ProfileTemplateInput`: no clock, no store, no GitHub
// read. The result is the full configuration a new profile is made of — views, badge policy,
// notification mode, blocker rules and team context — because those are exactly the parts a
// `ProfileDraft` cannot carry. Committing it is the host's single transaction, not this file's.

/// The four starting points offered in the New Profile… sheet.
enum ProfileTemplateKind: String, Codable, Sendable, CaseIterable {
    case personalDaily = "personal_daily"
    case focusMode = "focus_mode"
    case teamDelivery = "team_delivery"
    case releaseWatch = "release_watch"

    /// A default name, and the one the sheet shows before anything is typed: every template is
    /// valid without a name, so none of them can be blocked on an empty field.
    var defaultName: String {
        switch self {
        case .personalDaily: return "Personal Daily"
        case .focusMode: return "Focus Mode"
        case .teamDelivery: return "Team Delivery"
        case .releaseWatch: return "Release Watch"
        }
    }

    var icon: String {
        switch self {
        case .personalDaily: return "sun.max"
        case .focusMode: return "moon.zzz"
        case .teamDelivery: return "person.3"
        case .releaseWatch: return "flag.checkered"
        }
    }

    /// One line the sheet shows under the title: what the profile ends up watching.
    var summary: String {
        switch self {
        case .personalDaily:
            return String(localized: "All, My PRs, Reviews and Milestones — the everyday overview.")
        case .focusMode:
            return String(localized: "Quieter notifications and a smaller badge; the same views.")
        case .teamDelivery:
            return String(localized: "Milestones, Unassigned and Blocked, scoped to a GitHub team.")
        case .releaseWatch:
            return String(localized: "Track one open milestone in one repository.")
        }
    }

    /// Which inputs the sheet has to ask for. Everything not listed here stays at its default.
    var asksForTeam: Bool { self == .teamDelivery }
    var asksForMilestone: Bool { self == .releaseWatch }
    var asksForMembers: Bool { self == .teamDelivery }
}

/// What the person typed into the sheet. Free text throughout: every field a directory read could
/// suggest still accepts a hand-typed value, because a read can fail or be unavailable.
struct ProfileTemplateInput: Equatable, Sendable {
    /// Blank means "use the template's default name".
    var name: String = ""
    /// Blank means "derive one from the name".
    var id: String = ""
    var organization: String = ""
    var teamSlug: String = ""
    var members: [String] = []
    /// `owner/name`, as typed or picked from the org's repositories.
    var milestoneRepository: String = ""
    var milestoneTitle: String = ""
    var milestoneNumber: Int? = nil
    /// The profile's rules. The host passes the preset it chose; the template only carries it.
    var blockerRules: BlockerRules = BlockerRules()

    init() {}

    init(
        name: String = "",
        id: String = "",
        organization: String = "",
        teamSlug: String = "",
        members: [String] = [],
        milestoneRepository: String = "",
        milestoneTitle: String = "",
        milestoneNumber: Int? = nil,
        blockerRules: BlockerRules = BlockerRules()
    ) {
        self.name = name
        self.id = id
        self.organization = organization
        self.teamSlug = teamSlug
        self.members = members
        self.milestoneRepository = milestoneRepository
        self.milestoneTitle = milestoneTitle
        self.milestoneNumber = milestoneNumber
        self.blockerRules = blockerRules
    }
}

/// Why a template cannot be built yet. Each case is something the sheet can point at, and none of
/// them is reachable from a template's own defaults.
enum ProfileTemplateIssue: Equatable, Sendable {
    /// The typed organization has no team slug (or the other way round).
    case incompleteTeam
    /// The release watch's repository is not `owner/name`.
    case invalidRepository(String)
    case missingMilestoneTitle
    /// The name or identifier a derived value produced is not one a profile may have.
    case invalidIdentifier(String)
    case invalidName(String)

    var message: String {
        switch self {
        case .incompleteTeam:
            return String(localized: "Enter both the organization and the team, or leave both empty.")
        case .invalidRepository(let value):
            return String(localized: "\"\(value)\" is not owner/name.")
        case .missingMilestoneTitle:
            return String(localized: "Choose or type the milestone to watch.")
        case .invalidIdentifier(let value):
            return String(localized: "\"\(value)\" is not a valid profile identifier.")
        case .invalidName(let value):
            return String(localized: "\"\(value)\" is not a valid profile name.")
        }
    }
}

/// A complete new profile, before it has a place in `profiles.json`.
///
/// Carries every field the store needs, not just the ones a `ProfileDraft` owns: a Focus Mode
/// profile's badge policy and a Team Delivery profile's GitHub team would otherwise be lost between
/// the sheet and the write.
struct ProfileTemplateOutcome: Equatable, Sendable {
    var template: ProfileTemplateKind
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
    /// The milestone a release-watch profile was built to follow; nil for the other templates.
    var watchedMilestone: MilestoneBinding?

    /// The value the store persists. Timestamps are the caller's: the store owns "when", and a
    /// template that invented one would make a creation unreproducible.
    func profile(createdAt: Date? = nil, updatedAt: Date? = nil) -> Profile {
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
            teamContext: teamContext,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    /// The pinned views this profile is created with, in slot order after `All`.
    var pinnedViewIDs: [String] {
        BuiltinViews.normalized(views).filter(\.display.pinned).map(\.id)
    }
}

enum ProfileTemplateFactory {
    /// The badge a Focus Mode profile keeps: the two views whose PRs are the person's own work, and
    /// only the ones actually blocked.
    static let focusBadgePolicy = BadgePolicy(
        includeViewIds: [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID],
        countMode: .blockedOnly
    )

    /// Everything that stops `kind` being built from `input`. Empty means "build it".
    static func issues(
        for kind: ProfileTemplateKind,
        input: ProfileTemplateInput,
        takenNames: Set<String> = [],
        takenIdentifiers: Set<String> = []
    ) -> [ProfileTemplateIssue] {
        var issues: [ProfileTemplateIssue] = []
        let name = resolvedName(kind, input, takenNames: takenNames)
        let nameIsValid = Profile.nameLengthRange.contains(name.count)
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
        if !nameIsValid { issues.append(.invalidName(name)) }
        let id = resolvedIdentifier(
            kind,
            input,
            takenNames: takenNames,
            takenIdentifiers: takenIdentifiers
        )
        if !isValidIdentifier(id) { issues.append(.invalidIdentifier(id)) }

        if kind.asksForTeam {
            let org = trimmed(input.organization)
            let slug = trimmed(input.teamSlug)
            if org.isEmpty != slug.isEmpty { issues.append(.incompleteTeam) }
        }
        if kind.asksForMilestone {
            let repo = trimmed(input.milestoneRepository)
            if !repo.isEmpty && !isRepository(repo) { issues.append(.invalidRepository(repo)) }
            if repo.isEmpty || trimmed(input.milestoneTitle).isEmpty {
                issues.append(.missingMilestoneTitle)
            }
        }
        return issues
    }

    /// Builds the profile, or nil when `issues(for:input:)` has something to say.
    static func make(
        kind: ProfileTemplateKind,
        input: ProfileTemplateInput,
        takenNames: Set<String> = [],
        takenIdentifiers: Set<String> = []
    ) -> ProfileTemplateOutcome? {
        guard issues(
            for: kind,
            input: input,
            takenNames: takenNames,
            takenIdentifiers: takenIdentifiers
        ).isEmpty else { return nil }
        let name = resolvedName(kind, input, takenNames: takenNames)
        let id = resolvedIdentifier(
            kind,
            input,
            takenNames: takenNames,
            takenIdentifiers: takenIdentifiers
        )

        switch kind {
        case .personalDaily:
            return outcome(
                kind: kind, id: id, name: name,
                views: RecommendedViews.applying(to: [], preset: .personal),
                notificationMode: .normal,
                badgePolicy: nil,
                rules: input.blockerRules,
                team: nil
            )
        case .focusMode:
            return outcome(
                kind: kind, id: id, name: name,
                views: RecommendedViews.applying(to: [], preset: .personal),
                notificationMode: .focusMute,
                badgePolicy: focusBadgePolicy,
                rules: input.blockerRules,
                team: nil
            )
        case .teamDelivery:
            let org = trimmed(input.organization)
            let slug = trimmed(input.teamSlug)
            let members = input.members
                .map { trimmed($0) }
                .filter { !$0.isEmpty }
                .map(TeamMemberEntry.init)
            // "Skip the team for now" is still a syncable team profile: the source says the roster
            // comes from GitHub, and a nil cache simply means nothing was read yet. A `.manual`
            // roster would instead promise a hand-written list that does not exist, and the store
            // refuses an empty one.
            let source: MemberSource
            if org.isEmpty {
                source = .githubTeam
            } else {
                source = members.isEmpty ? .githubTeam : .hybrid
            }
            let team = TeamContext(
                memberSource: source,
                members: members,
                githubTeam: org.isEmpty ? nil : GitHubTeamCache(org: org, slug: slug)
            )
            let scope = org.isEmpty ? nil : SavedViewTeamScope(org: org, teamSlug: slug)
            return outcome(
                kind: kind, id: id, name: name,
                views: RecommendedViews.applying(
                    to: [],
                    preset: .team,
                    defaults: input.blockerRules,
                    teamScope: scope
                ),
                notificationMode: .normal,
                badgePolicy: nil,
                rules: input.blockerRules,
                team: team
            )
        case .releaseWatch:
            let binding = MilestoneBinding(
                repo: trimmed(input.milestoneRepository),
                title: trimmed(input.milestoneTitle),
                number: input.milestoneNumber
            )
            let releaseView = SavedViewDefinition(
                id: releaseViewID(for: binding),
                name: trimmed(input.milestoneTitle),
                icon: "flag.checkered",
                kind: .milestone,
                source: SavedViewSource(milestone: binding),
                blockerRules: ViewBlockerRules(),
                display: ViewDisplay(pinned: true, groupBy: .blocker, sortBy: .blockerSeverity),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand),
                notifications: ViewNotificationSettings()
            )
            // Only the release view is pinned: the fixed `All` slot plus three recommended views
            // would leave the milestone itself out of the bar that the profile exists for.
            var views = BuiltinViews.normalized([]).map { view -> SavedViewDefinition in
                var copy = view
                copy.display.pinned = false
                return copy
            }
            views.append(releaseView)
            var result = outcome(
                kind: kind, id: id, name: name,
                views: views,
                notificationMode: .normal,
                badgePolicy: nil,
                rules: input.blockerRules,
                team: nil
            )
            result.watchedMilestone = binding
            return result
        }
    }

    // MARK: - Names and identifiers

    static func resolvedName(
        _ kind: ProfileTemplateKind,
        _ input: ProfileTemplateInput,
        takenNames: Set<String> = []
    ) -> String {
        let typed = trimmed(input.name)
        guard typed.isEmpty else { return typed }
        return uniqueName(base: kind.defaultName, taken: takenNames)
    }

    static func resolvedIdentifier(
        _ kind: ProfileTemplateKind,
        _ input: ProfileTemplateInput,
        takenNames: Set<String> = [],
        takenIdentifiers: Set<String> = []
    ) -> String {
        let typed = trimmed(input.id)
        if !typed.isEmpty { return typed }
        let base = identifier(from: resolvedName(kind, input, takenNames: takenNames))
        return uniqueIdentifier(base: base, taken: takenIdentifiers)
    }

    /// Only automatic values are adjusted; an explicitly typed name or id is handed to the store
    /// untouched so its own duplicate checks stay in charge.
    private static func uniqueName(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var index = 2
        while true {
            let candidate = fit(base, suffix: " (\(index))", to: Profile.nameLengthRange.upperBound)
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    private static func uniqueIdentifier(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var index = 2
        while true {
            let candidate = fit(base, suffix: "-\(index)", to: Profile.maxIdentifierLength)
            if isValidIdentifier(candidate) && !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    private static func fit(_ base: String, suffix: String, to limit: Int) -> String {
        let room = max(1, limit - suffix.count)
        let head = String(base.prefix(room))
        let trimmed = head.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return (trimmed.isEmpty ? String(head.prefix(1)) : trimmed) + suffix
    }

    /// A name turned into an identifier: lower-case, runs of anything else collapsed to `-`, and a
    /// leading `p-` when the first surviving character could not start one. Deterministic, so the
    /// sheet can show the id it will create before the person presses Create.
    static func identifier(from name: String) -> String {
        var slug = ""
        var pendingDash = false
        for character in name.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                if pendingDash, !slug.isEmpty { slug.append("-") }
                pendingDash = false
                slug.append(character)
            } else {
                pendingDash = !slug.isEmpty
            }
        }
        if slug.isEmpty { return "p-profile" }
        if slug.count < 2 { return "p-\(slug)" }
        if slug.count > Profile.maxIdentifierLength {
            slug = String(slug.prefix(Profile.maxIdentifierLength))
        }
        return slug
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        value.count <= Profile.maxIdentifierLength
            && value.range(of: Profile.idPattern, options: .regularExpression) != nil
    }

    /// The custom view a release-watch profile watches its milestone through. Named after the
    /// milestone so two releases in one repository cannot collide in the same catalog.
    static func releaseViewID(for binding: MilestoneBinding) -> String {
        let repo = binding.repo.replacingOccurrences(of: "/", with: "-")
        let base = identifier(from: "release-\(repo)-\(binding.title)")
        let capped = String(base.prefix(56))
        if capped.count < 2 { return "release-watch" }
        return isValidIdentifier(capped) ? capped : "release-watch"
    }

    // MARK: - Helpers

    private static func outcome(
        kind: ProfileTemplateKind,
        id: String,
        name: String,
        views: [SavedViewDefinition],
        notificationMode: NotificationMode,
        badgePolicy: BadgePolicy?,
        rules: BlockerRules,
        team: TeamContext?
    ) -> ProfileTemplateOutcome {
        ProfileTemplateOutcome(
            template: kind,
            id: id,
            name: name,
            kind: kind == .teamDelivery ? .team : .personal,
            icon: kind.icon,
            accent: nil,
            views: views,
            badgePolicy: badgePolicy,
            defaultBlockerRules: rules,
            notificationMode: notificationMode,
            inactiveBehavior: .quiet,
            teamContext: team,
            watchedMilestone: nil
        )
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isRepository(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return !parts[0].isEmpty && !parts[1].isEmpty
    }
}

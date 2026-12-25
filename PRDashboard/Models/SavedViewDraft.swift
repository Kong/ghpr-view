import Foundation

/// Stable code plus a human-readable message: Settings switches on the type, shows the
/// message, and never parses text.
struct DraftIssueDescription: Equatable, Sendable {
    var code: String
    var message: String
}

extension ViewRefreshPolicy {
    /// The refresh-policy checks every editor shares: the Views editor, the Profiles Advanced
    /// section and both Save paths read the same rules instead of restating the bounds.
    var validationIssues: [DraftValidationIssue] {
        var issues: [DraftValidationIssue] = []
        if intervalSeconds < ViewRefreshPolicy.minimumIntervalSeconds {
            issues.append(.intervalTooShort(intervalSeconds))
        }
        if !ViewRefreshPolicy.maxItemsRange.contains(maxItems) {
            issues.append(.maxItemsOutOfRange(maxItems))
        }
        return issues
    }
}

enum DraftValidationIssue: Equatable, Sendable {
    case missingName
    case nameTooLong(Int)
    case invalidIdentifier(String)
    case identifierTaken(String)
    case missingQuery
    /// The Labels template takes exactly one label, so zero or several is a refusal, not a warning.
    case labelTemplateNeedsOneLabel
    case missingMilestoneRepo
    case missingMilestoneTitle
    /// A pure number was typed (or changed) and has not been turned into the milestone's title
    /// yet. Filtering is by title, so a number that names no milestone, or one nobody looked up,
    /// cannot be saved: it would produce a view that matches nothing while looking configured.
    case milestoneNumberUnresolved(Int)
    case invalidRepo(String)
    case intervalTooShort(Int)
    case maxItemsOutOfRange(Int)

    var code: String {
        switch self {
        case .missingName: return "missing_name"
        case .nameTooLong: return "name_too_long"
        case .invalidIdentifier: return "invalid_identifier"
        case .identifierTaken: return "identifier_taken"
        case .missingQuery: return "missing_query"
        case .labelTemplateNeedsOneLabel: return "label_template_needs_one_label"
        case .missingMilestoneRepo: return "missing_milestone_repo"
        case .missingMilestoneTitle: return "missing_milestone_title"
        case .milestoneNumberUnresolved: return "milestone_number_unresolved"
        case .invalidRepo: return "invalid_repo"
        case .intervalTooShort: return "interval_too_short"
        case .maxItemsOutOfRange: return "max_items_out_of_range"
        }
    }

    var message: String {
        switch self {
        case .missingName:
            return String(localized: "Enter a name for this view.")
        case .nameTooLong(let length):
            return String(localized: "Names are limited to \(SavedViewDefinition.nameLengthRange.upperBound) characters; this one has \(length).")
        case .invalidIdentifier(let identifier):
            return String(localized: "The view ID \(identifier) is invalid: start with a lowercase letter or digit and use only lowercase letters, digits, - and _.")
        case .identifierTaken(let identifier):
            return String(localized: "The view ID \(identifier) is already in use.")
        case .missingQuery:
            return String(localized: "A search view needs a GitHub search query.")
        case .labelTemplateNeedsOneLabel:
            return String(localized: "A Labels template takes exactly one label; type it as label:NAME.")
        case .missingMilestoneRepo:
            return String(localized: "Choose a repository for this milestone view.")
        case .missingMilestoneTitle:
            return String(localized: "Enter the milestone's title, or its number.")
        case .milestoneNumberUnresolved(let number):
            return String(localized: "Milestone #\(number) could not be turned into a title for this repository. Check the number, or type the milestone title.")
        case .invalidRepo(let repo):
            return String(localized: "The repository \(repo) must be written as owner/name.")
        case .intervalTooShort(let seconds):
            return String(localized: "The refresh interval must be at least \(ViewRefreshPolicy.minimumIntervalSeconds) seconds; this one is \(seconds).")
        case .maxItemsOutOfRange(let value):
            let range = ViewRefreshPolicy.maxItemsRange
            return String(localized: "The list size must be between \(range.lowerBound) and \(range.upperBound); this one is \(value).")
        }
    }

    var description: DraftIssueDescription { DraftIssueDescription(code: code, message: message) }
}

enum DraftWarningCode: String, Equatable, Sendable {
    case missingIsPR = "missing_is_pr"
    case notificationsOffWithTriggers = "notifications_off_with_triggers"
}

struct DraftWarning: Equatable, Sendable {
    var code: DraftWarningCode
    var message: String
}

enum DraftValidation: Equatable, Sendable {
    case ok(SavedViewDefinition, warnings: [DraftWarning])
    case invalid([DraftValidationIssue])

    var definition: SavedViewDefinition? {
        if case .ok(let definition, _) = self { return definition }
        return nil
    }
}

/// What the Settings form edits. It is deliberately not the persisted type: an unsaved
/// draft may have no ID yet, and validating it must not write anything or touch the
/// network. `validateDraft` is the only bridge from form state to a stored definition.
struct SavedViewDraft: Equatable, Sendable {
    /// Set when editing an existing view; `nil` for a new one.
    var existingID: String?
    var name: String
    var icon: String?
    var kind: SavedViewKind
    var query: String
    var milestoneRepo: String
    /// What the person typed in the one milestone field: a GitHub number (`42`) or the
    /// milestone's title (`aigw-2.4.1`). The field is one because they are one choice to make.
    var milestoneIdentifier: String
    /// The repository and identifier `milestoneTitle`/`milestoneNumber` belong to, as one key (see
    /// `milestoneResolutionKey`). Set when the editor opens on an existing view and when a number
    /// was resolved. While the editor still holds it, the stored title and number are kept exactly
    /// as they were: renaming a view must not rewrite what its milestone means, and opening an
    /// existing view must work with no network at all.
    ///
    /// The repository is part of the key because a number means `repo#number`: the same title in
    /// another repository is another milestone, and letting a resolved number survive a repository
    /// change would point the counters at a milestone the view does not describe.
    var milestoneResolvedFor: String
    /// The milestone's title — the fact filtering compares. Nil until a number is resolved.
    var milestoneTitle: String?
    /// The milestone's GitHub number — the key counters are read by. Nil for a title-only view.
    var milestoneNumber: Int?
    var includeMerged: Bool
    var additionalQuery: String
    var blockerRules: ViewBlockerRules
    var display: ViewDisplay
    var refreshPolicy: ViewRefreshPolicy
    var notifications: ViewNotificationSettings
    var isHidden: Bool

    init(
        existingID: String? = nil,
        name: String = "",
        icon: String? = nil,
        kind: SavedViewKind = .search,
        query: String = "",
        milestoneRepo: String = "",
        milestoneIdentifier: String = "",
        milestoneTitle: String? = nil,
        milestoneNumber: Int? = nil,
        includeMerged: Bool = true,
        additionalQuery: String = "",
        blockerRules: ViewBlockerRules = ViewBlockerRules(),
        display: ViewDisplay = ViewDisplay(),
        refreshPolicy: ViewRefreshPolicy = ViewRefreshPolicy(),
        notifications: ViewNotificationSettings = ViewNotificationSettings(),
        isHidden: Bool = false
    ) {
        self.existingID = existingID
        self.name = name
        self.icon = icon
        self.kind = kind
        self.query = query
        self.milestoneRepo = milestoneRepo
        self.milestoneIdentifier = milestoneIdentifier
        self.milestoneResolvedFor = Self.milestoneResolutionKey(repo: milestoneRepo, identifier: milestoneIdentifier)
        self.milestoneTitle = milestoneTitle
        self.milestoneNumber = milestoneNumber
        self.includeMerged = includeMerged
        self.additionalQuery = additionalQuery
        self.blockerRules = blockerRules
        self.display = display
        self.refreshPolicy = refreshPolicy
        self.notifications = notifications
        self.isHidden = isHidden
    }

    init(editing view: SavedViewDefinition) {
        self.init(
            existingID: view.id,
            name: view.name,
            icon: view.icon,
            kind: view.kind,
            query: view.source.query ?? "",
            milestoneRepo: view.source.milestone?.repo ?? "",
            milestoneIdentifier: view.source.milestone?.title ?? "",
            milestoneTitle: view.source.milestone?.title,
            milestoneNumber: view.source.milestone?.number,
            includeMerged: view.source.milestone?.includeMerged ?? true,
            additionalQuery: view.source.milestone?.additionalQuery ?? "",
            blockerRules: view.blockerRules,
            display: view.display,
            refreshPolicy: view.refreshPolicy,
            notifications: view.notifications,
            isHidden: view.isHidden
        )
    }

    /// The value `milestoneResolvedFor` holds: the repository an answer about an identifier belongs
    /// to, and the identifier itself.
    ///
    /// The repository is compared case-insensitively because filtering compares repository names
    /// that way — `SampleOrg/Client` and `sampleorg/client` are the same milestone's home, and retyping the case
    /// must not throw away a number that is still correct.
    static func milestoneResolutionKey(repo: String, identifier: String) -> String {
        let trimmedRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedIdentifier = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(trimmedRepo)|\(trimmedIdentifier)"
    }

    /// The key the editor's current repository and identifier would have. A stored answer counts
    /// only while this still equals `milestoneResolvedFor`.
    var currentMilestoneResolutionKey: String {
        Self.milestoneResolutionKey(repo: milestoneRepo, identifier: milestoneIdentifier)
    }

    /// The number this editor can honestly show as resolved, or nil when there is none to show.
    ///
    /// A number is displayable only if the draft actually holds one for the repository and
    /// identifier it still names. A title that merely looks like digits (`2026`) holds no number,
    /// and an answer read for a repository the editor has since changed is no longer this view's
    /// number — saying either out loud would put a `#…` on screen that the Save would not write.
    /// The last saved title still shows; only the number is withheld.
    var resolvedNumberForDisplay: Int? {
        guard let number = milestoneNumber,
              milestoneResolvedFor == currentMilestoneResolutionKey,
              let title = milestoneTitle, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return number
    }
}

/// A search view's query seen two ways: the conditions the form can show, and everything
/// else the user typed. Unknown tokens are carried verbatim and in order, so opening the
/// editor and pressing Save cannot silently rewrite a query the form does not model.
///
/// The form holds one state, so repeated or conflicting `is:` tokens collapse to the last
/// one. That is the only thing this type does not give back unchanged.
struct SearchQueryConditions: Equatable, Sendable {
    enum State: String, Equatable, Sendable {
        case open
        case closed
    }

    var state: State?
    var assignedToViewer = false
    var reviewRequestedFromViewer = false
    var labels: [String] = []
    /// Tokens the form does not model, in the order they were written.
    var other: [String] = []

    init(
        state: State? = nil,
        assignedToViewer: Bool = false,
        reviewRequestedFromViewer: Bool = false,
        labels: [String] = [],
        other: [String] = []
    ) {
        self.state = state
        self.assignedToViewer = assignedToViewer
        self.reviewRequestedFromViewer = reviewRequestedFromViewer
        self.labels = labels
        self.other = other
    }

    init(query: String) {
        self.init()
        for token in Self.tokens(in: query) {
            switch token {
            case "is:open":
                state = .open
            case "is:closed":
                state = .closed
            case "assignee:@me":
                assignedToViewer = true
            case "review-requested:@me":
                reviewRequestedFromViewer = true
            default:
                if token.hasPrefix("label:"), token.count > "label:".count {
                    labels.append(String(token.dropFirst("label:".count)))
                } else {
                    other.append(token)
                }
            }
        }
    }

    /// Splits a query into tokens, keeping a double-quoted span inside the token it qualifies.
    ///
    /// GitHub search treats `label:"help wanted"` as one qualified value. Splitting on
    /// whitespace would cut it into `label:"help` and `wanted"`, and re-serializing then moves
    /// the second fragment away from the qualifier: `is:pr label:"help wanted" label:bug` came
    /// back as `label:"help label:bug is:pr wanted"`, silently changing what the view selects.
    static func tokens(in query: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var insideQuotes = false
        var escaped = false

        for character in query {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if insideQuotes, character == "\\" {
                current.append(character)
                escaped = true
                continue
            }
            if character == "\"" {
                insideQuotes.toggle()
                current.append(character)
                continue
            }
            if !insideQuotes, character.isWhitespace {
                if !current.isEmpty { tokens.append(current) }
                current = ""
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    /// The conditions first, in a fixed order, then whatever the user wrote that the form
    /// does not show.
    var query: String {
        var tokens: [String] = []
        if let state { tokens.append("is:\(state.rawValue)") }
        if assignedToViewer { tokens.append("assignee:@me") }
        if reviewRequestedFromViewer { tokens.append("review-requested:@me") }
        tokens.append(contentsOf: labels.map { "label:\($0)" })
        tokens.append(contentsOf: other)
        return tokens.joined(separator: " ")
    }
}

/// What the editor shows after asking for a preview. It holds only what the app already
/// evaluated: it fetches nothing, writes nothing and sends no reminder, so pressing
/// preview and pressing cancel both leave `views.json` and the reminder outbox untouched.
///
/// The list is capped: at most `fetchedLimit` rows are kept and only the first `shownLimit`
/// are displayed, with the total shown beside them.
struct SavedViewDraftPreview: Equatable, Sendable {
    static let fetchedLimit = 5
    static let shownLimit = 3

    /// Why the answer cannot be shown as a plain "0 results".
    enum Gap: Equatable, Sendable {
        /// This round cannot say which PRs belong to the view.
        case membershipUnknown
        /// These sources could not be read, so absence proves nothing.
        case sourcesUnreadable([String])
    }

    let shown: [SavedViewEvaluationPR]
    /// How many rows the preview kept, never more than `fetchedLimit`.
    let fetched: Int
    /// The number of matching PRs, or nil when that cannot be known. An unknown total is
    /// never rendered as zero.
    let total: Int?
    let gaps: [Gap]

    init(evaluation: SavedViewEvaluation) {
        let capped = Array(evaluation.prs.prefix(Self.fetchedLimit))
        shown = Array(capped.prefix(Self.shownLimit))
        fetched = capped.count
        total = evaluation.membershipKnown ? evaluation.prs.count : nil

        var gaps: [Gap] = []
        if !evaluation.membershipKnown { gaps.append(.membershipUnknown) }
        if !evaluation.incompleteSources.isEmpty { gaps.append(.sourcesUnreadable(evaluation.incompleteSources)) }
        self.gaps = gaps
    }

    /// True only when the preview can honestly say "this is the whole answer".
    var isComplete: Bool { gaps.isEmpty }

    /// The line next to the rows: the shown count, the fetched count and the total, each
    /// stated only when it is known.
    var summary: String {
        let shownText = String(localized: "\(shown.count) of \(fetched) fetched")
        guard let total else { return shownText + String(localized: ", total unknown") }
        let matches = String(localized: total == 1 ? ", \(total) match" : ", \(total) matches")
        return shownText + matches
    }
}

enum SavedViewsDraftValidator {

    /// Turns form state into a definition, or explains exactly what is wrong. Pure:
    /// no persistence, no network, no clock.
    ///
    /// `takenIDs` is the set of identifiers the caller's draft already holds. Validation
    /// must see them: two views added before Save are both new, so the saved document alone
    /// cannot tell the second one that its ID is spoken for, and `commitEditing` would then
    /// replace the first entry instead of refusing the duplicate. Names that normalize to the
    /// same slug (`Team/Repo` and `Team Repo`) collide the same way.
    static func validate(
        _ draft: SavedViewDraft,
        existing document: SavedViewsDocument?,
        takenIDs: Set<String> = []
    ) -> DraftValidation {
        var issues: [DraftValidationIssue] = []

        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { issues.append(.missingName) }
        if name.count > SavedViewDefinition.nameLengthRange.upperBound {
            issues.append(.nameTooLong(name.count))
        }

        let identifier = draft.existingID ?? Self.slug(from: name)
        if !identifier.isEmpty,
           identifier.range(of: SavedViewDefinition.idPattern, options: .regularExpression) == nil {
            issues.append(.invalidIdentifier(identifier))
        }
        if draft.existingID == nil,
           document?.view(id: identifier) != nil || takenIDs.contains(identifier) {
            issues.append(.identifierTaken(identifier))
        }

        switch draft.kind {
        case .search:
            if draft.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.missingQuery)
            }
        case .milestone:
            let repo = draft.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            if repo.isEmpty {
                issues.append(.missingMilestoneRepo)
            } else if repo.split(separator: "/").count != 2 {
                issues.append(.invalidRepo(repo))
            }
            let milestone = draft.milestoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if milestone.isEmpty {
                issues.append(.missingMilestoneTitle)
            } else if let number = Int(milestone),
                      draft.milestoneResolvedFor != draft.currentMilestoneResolutionKey
                        || (draft.milestoneTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Digits name a milestone only through the title filtering compares, so a number
                // nobody has looked up is refused instead of saved as a view that can never match.
                // Looking it up is for this repository only: the same digits in another repository
                // are another milestone, so changing the repository asks for a fresh lookup.
                issues.append(.milestoneNumberUnresolved(number))
            }
        case .builtin:
            break
        }

        // A file written by an older build may carry an out-of-bounds policy. Leave an untouched
        // legacy value alone; a new view or a policy edited in this draft still has to pass.
        let existingPolicy = draft.existingID.flatMap { document?.view(id: $0)?.refreshPolicy }
        if existingPolicy != draft.refreshPolicy {
            issues.append(contentsOf: draft.refreshPolicy.validationIssues)
        }

        guard issues.isEmpty else { return .invalid(issues) }

        var source = SavedViewSource()
        switch draft.kind {
        case .search:
            source.query = draft.query.trimmingCharacters(in: .whitespacesAndNewlines)
        case .milestone:
            // The one field drives both facts: digits are a number whose title the lookup supplied,
            // text *is* the title. A text identifier that was not edited keeps the stored number,
            // so renaming a view leaves its milestone binding — and its counters — untouched.
            let milestone = draft.milestoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let typedNumber = Int(milestone)
            // A stored number belongs to the repository it was read in. Both spellings — digits and
            // a title — keep it only while the editor still names that repository and that
            // identifier; anything else drops it, and digits are then refused as unresolved rather
            // than saved against a milestone in a repository the person has left.
            let resolvedHere = draft.milestoneResolvedFor == draft.currentMilestoneResolutionKey
            let title = typedNumber == nil ? milestone : (resolvedHere ? (draft.milestoneTitle ?? "") : "")
            let number = resolvedHere ? draft.milestoneNumber : nil
            source.milestone = MilestoneBinding(
                repo: draft.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines),
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                number: number,
                includeMerged: draft.includeMerged,
                additionalQuery: draft.additionalQuery.nilIfBlank
            )
        case .builtin:
            break
        }

        let definition = SavedViewDefinition(
            id: identifier,
            name: name,
            icon: draft.icon,
            kind: draft.kind,
            scope: draft.existingID == nil ? .personal : (document?.view(id: identifier)?.scope ?? .personal),
            source: source,
            blockerRules: draft.blockerRules,
            display: draft.display,
            refreshPolicy: draft.refreshPolicy,
            notifications: draft.notifications,
            isHidden: draft.isHidden
        )

        var warnings: [DraftWarning] = []
        if draft.kind == .search, !draft.query.contains("is:pr") {
            warnings.append(DraftWarning(code: .missingIsPR, message: "The query has no is:pr, it will be added automatically."))
        }
        if draft.notifications.mode == .off, !draft.notifications.triggers.isEmpty {
            warnings.append(DraftWarning(code: .notificationsOffWithTriggers, message: "Reminders are off, so the selected triggers will not fire."))
        }
        return .ok(definition, warnings: warnings)
    }

    /// Stable, pattern-compliant identifier derived from the name. IDs stay ASCII on
    /// purpose: CLI and MCP quote them directly, so a non-ASCII name falls back to a
    /// hash instead of producing an ID that needs escaping. Not unique by itself; the
    /// duplicate check above is what makes it safe.
    static func slug(from name: String) -> String {
        let lowercased = name.lowercased()
        var scalars: [Character] = []
        var lastWasSeparator = false
        for character in lowercased {
            let isASCIIAlphanumeric = character.isASCII && (character.isLetter || character.isNumber)
            if isASCIIAlphanumeric {
                scalars.append(character)
                lastWasSeparator = false
            } else if !lastWasSeparator, !scalars.isEmpty {
                scalars.append("-")
                lastWasSeparator = true
            }
        }
        while scalars.last == "-" { scalars.removeLast() }
        var slug = String(scalars.prefix(55))
        if slug.count < 2 {
            let digest = FNV1a.hash(Data(name.utf8))
            slug = "view-" + String(format: "%08x", UInt32(truncatingIfNeeded: digest))
        }
        return slug
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

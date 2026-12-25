#if DEBUG || GHPR_PROFILE
import Foundation

// The saved-view shape the Settings surface edits, before #16 lands its configuration model.
//
// Names carry a `Fixture` prefix on purpose: #16 owns the canonical `SavedView` type, and these
// are a seam for the Settings work and its tests only. When #16 arrives, the store protocol below
// is re-implemented on top of it and these types go away instead of being migrated.

/// What a saved view lists.
enum FixtureSavedViewKind: String, CaseIterable, Identifiable {
    case search
    case milestone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .search: return "Search"
        case .milestone: return "Milestone"
        }
    }
}

/// A view belongs either to this person or to a team package.
enum FixtureSavedViewScope: String, CaseIterable, Identifiable {
    case personal
    case team

    var id: String { rawValue }

    var title: String {
        switch self {
        case .personal: return "Personal"
        case .team: return "Team"
        }
    }
}

/// Where a view gets its rows from. Exactly one member is set, matching `FixtureSavedViewKind`.
struct FixtureSavedViewSource: Equatable {
    var query: String?
    var milestone: FixtureSavedViewMilestone?

    static func search(_ query: String) -> Self {
        Self(query: query, milestone: nil)
    }

    static func milestone(_ milestone: FixtureSavedViewMilestone) -> Self {
        Self(query: nil, milestone: milestone)
    }
}

/// A milestone is kept by repository and number, because its title gets renamed.
struct FixtureSavedViewMilestone: Equatable {
    var repository: String
    var title: String
    var number: Int
    var includeMerged: Bool = true
    /// Rows outside the milestone that belong next to it.
    var additionalQuery: String = ""
}

enum FixtureSavedViewSort: String, CaseIterable, Identifiable {
    case blockerPriority
    case updatedAt
    case number

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blockerPriority: return "Blockers first"
        case .updatedAt: return "Recently updated"
        case .number: return "Pull request number"
        }
    }
}

struct FixtureSavedViewDisplay: Equatable {
    var sort: FixtureSavedViewSort = .blockerPriority
    var showsBlockerCount: Bool = true
    /// Progress is merged / (merged + open); filters and list limits never move that denominator.
    var showsMilestoneProgress: Bool = true
}

struct FixtureSavedViewRefresh: Equatable {
    var intervalSeconds: Int = 300
    var refreshOnOpen: Bool = false
}

enum FixtureSavedViewReminderMode: String, CaseIterable, Identifiable {
    case off
    case badgeOnly
    case digest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .badgeOnly: return "Badge only"
        case .digest: return "30-minute digest"
        }
    }
}

struct FixtureSavedViewReminders: Equatable {
    var mode: FixtureSavedViewReminderMode = .off
}

/// The advanced rules a view is evaluated with. #16 owns the canonical type; this copy gives the
/// Settings surface its fields until then.
struct FixtureSavedViewBlockerRules: Equatable {
    var excludeWeekendsForStaleness: Bool = true
    var ignoreBotOnlyThreads: Bool = true
    var treatOptionalCIFailureAsBlocked: Bool = false
    var allowReadyWithoutReview: Bool = false
}

struct FixtureSavedView: Identifiable, Equatable {
    var id: String
    var name: String
    var icon: String
    var kind: FixtureSavedViewKind
    var scope: FixtureSavedViewScope
    var source: FixtureSavedViewSource
    var display: FixtureSavedViewDisplay = .init()
    var refresh: FixtureSavedViewRefresh = .init()
    var reminders: FixtureSavedViewReminders = .init()
    var blockers: FixtureSavedViewBlockerRules = .init()

    static func search(id: String = UUID().uuidString, name: String, query: String) -> Self {
        Self(id: id, name: name, icon: "magnifyingglass", kind: .search, scope: .personal, source: .search(query))
    }

    static func milestone(id: String = UUID().uuidString, name: String,
                          repository: String, title: String, number: Int) -> Self {
        Self(id: id, name: name, icon: "flag", kind: .milestone, scope: .personal,
             source: .milestone(FixtureSavedViewMilestone(repository: repository, title: title, number: number)))
    }

    /// A view without a source can list nothing, so it cannot be saved. The sentence is written for
    /// the person editing it.
    var validationError: String? {
        switch kind {
        case .search:
            let query = source.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if query.isEmpty { return "A search view needs a query." }
        case .milestone:
            guard let milestone = source.milestone else { return "A milestone view needs a milestone." }
            if milestone.repository.trimmingCharacters(in: .whitespaces).isEmpty || milestone.number <= 0 {
                return "A milestone view needs a repository and a number."
            }
        }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "A view needs a name." }
        return nil
    }

    /// The next free name, so adding a view twice does not create two identical entries.
    static func uniqueName(_ proposed: String, existing: [FixtureSavedView]) -> String {
        let taken = Set(existing.map(\.name))
        guard taken.contains(proposed) else { return proposed }
        var index = 2
        while taken.contains("\(proposed) \(index)") { index += 1 }
        return "\(proposed) \(index)"
    }
}

/// The store the Settings surface talks to.
///
/// It stays here, next to the fixture, so the temporary shape cannot leak out to other endpoints:
/// #16 re-implements this protocol over the real configuration model.
@MainActor
protocol FixtureSavedViewsProviding: AnyObject {
    var views: [FixtureSavedView] { get }
    func view(id: String) -> FixtureSavedView?
    func insert(_ view: FixtureSavedView) throws
    func update(_ view: FixtureSavedView) throws
    func remove(id: String) throws
    /// Move one view to a new position; the order is what Cmd+1…9 binds to.
    func move(id: String, to index: Int) throws
}

/// A draft-level remark the Settings page shows but does not block on. The page branches on
/// `code`; `message` is the sentence it displays.
struct FixtureSavedViewWarning: Equatable {
    enum Code: String, Equatable {
        case defaultFilled
        case queryNormalized
        case intervalClamped
        case milestoneTitleMismatch
    }

    var code: Code
    var message: String
}

/// What checking a draft answers: either a normalized copy with remarks, or the reasons it cannot
/// be saved. No network, no persistence.
enum FixtureDraftValidation: Equatable {
    case ok(normalized: FixtureSavedView, warnings: [FixtureSavedViewWarning])
    case invalid(reasons: [String])
}

/// What a team import would do, worked out without touching storage so the page can show it first.
struct FixtureImportPreview: Equatable {
    struct Skipped: Equatable {
        enum Reason: String, Equatable {
            case existingPersonal
            case duplicateIdentifier
            case invalidDefinition
        }

        var id: String
        var reason: Reason
        var message: String
    }

    var added: [FixtureSavedView]
    var updated: [FixtureSavedView]
    var skipped: [Skipped]
}

enum FixtureSavedViewsError: LocalizedError, Equatable {
    case duplicateIdentifier(String)
    case unknownView(String)
    case invalidView(String)
    /// A built-in view keeps its identifier, name, icon, kind and source: the app's own lists are
    /// those three, so renaming one would make the same list appear twice under different names.
    case builtinIsReadOnly(String)

    var errorDescription: String? {
        switch self {
        case .duplicateIdentifier(let id): return "A view with the identifier \(id) already exists."
        case .unknownView(let id): return "There is no view with the identifier \(id)."
        case .invalidView(let reason): return reason
        case .builtinIsReadOnly(let id): return "The built-in view \(id) cannot be renamed."
        }
    }
}

/// An in-memory store. Nothing here writes to disk: the Settings page edits a draft and only a
/// deliberate save reaches #16's storage.
@MainActor
final class FixtureSavedViewsStore: FixtureSavedViewsProviding {
    private(set) var views: [FixtureSavedView]

    init(views: [FixtureSavedView] = []) {
        self.views = views
    }

    func view(id: String) -> FixtureSavedView? {
        views.first { $0.id == id }
    }

    func insert(_ view: FixtureSavedView) throws {
        try validate(view)
        guard self.view(id: view.id) == nil else { throw FixtureSavedViewsError.duplicateIdentifier(view.id) }
        views.append(view)
    }

    func update(_ view: FixtureSavedView) throws {
        try validate(view)
        guard let index = views.firstIndex(where: { $0.id == view.id }) else {
            throw FixtureSavedViewsError.unknownView(view.id)
        }
        let existing = views[index]
        if existing.kind == .builtin || view.kind == .builtin {
            guard existing.kind == view.kind, existing.name == view.name, existing.icon == view.icon,
                  existing.source == view.source else {
                throw FixtureSavedViewsError.builtinIsReadOnly(view.id)
            }
        }
        views[index] = view
    }

    func remove(id: String) throws {
        guard views.contains(where: { $0.id == id }) else { throw FixtureSavedViewsError.unknownView(id) }
        views.removeAll { $0.id == id }
    }

    func move(id: String, to index: Int) throws {
        guard let current = views.firstIndex(where: { $0.id == id }) else {
            throw FixtureSavedViewsError.unknownView(id)
        }
        let view = views.remove(at: current)
        views.insert(view, at: min(max(index, 0), views.count))
    }

    private func validate(_ view: FixtureSavedView) throws {
        if let reason = view.validationError { throw FixtureSavedViewsError.invalidView(reason) }
    }
}

extension FixtureSavedViewsStore {
    /// Two views to start from, which is what the Settings surface shows before anyone saves.
    static func preview() -> FixtureSavedViewsStore {
        FixtureSavedViewsStore(views: [
            .search(id: "fixture-view-search", name: "Blocked on me", query: "is:open review-requested:@me"),
            .milestone(id: "fixture-view-milestone", name: "3.14", repository: "SampleOrg/sampleorg",
                       title: "3.14", number: 42)
        ])
    }
}
#endif

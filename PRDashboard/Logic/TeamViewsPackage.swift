import Foundation

enum TeamPackageError: Error, Equatable {
    case unsupportedVersion(Int)
    case nothingToExport
    /// The package could not be decoded; the payload is structured so Settings can switch
    /// on the exact violation instead of matching text.
    case invalidPackage(SavedViewsDecodeError)
    case encodingFailed
}

enum TeamImportSkipReason: String, Equatable, Sendable {
    /// A personal view already owns this ID; the import never overwrites personal work.
    case personalConflict = "personal_conflict"
    /// Built-in views are never shared, so an incoming entry with a built-in ID is ignored.
    case builtinConflict = "builtin_conflict"
    /// Only Search and Milestone views travel in a package.
    case unsupportedKind = "unsupported_kind"
    case invalidDefinition = "invalid_definition"

    /// Shown to the user; Settings switches on the reason, not on this text.
    var message: String {
        switch self {
        case .personalConflict:
            return "A personal view with this ID already exists here; the local one is kept."
        case .builtinConflict:
            return "Built-in views cannot be replaced by a team package."
        case .unsupportedKind:
            return "Only search and milestone views can be shared in a team package."
        case .invalidDefinition:
            return "This view definition is incomplete and was skipped."
        }
    }
}

/// One skipped entry: stable ID + reason + localisable message.
struct TeamImportSkip: Equatable, Sendable {
    var viewID: String
    var reason: TeamImportSkipReason
    var message: String

    init(viewID: String, reason: TeamImportSkipReason) {
        self.viewID = viewID
        self.reason = reason
        self.message = reason.message
    }
}

enum TeamImportChange: Equatable, Sendable {
    case added(String)
    case overwritten(String)
    case skipped(String, TeamImportSkipReason)

    var viewID: String {
        switch self {
        case .added(let id), .overwritten(let id), .skipped(let id, _): return id
        }
    }
}

/// What the user is shown before and after committing an import.
struct TeamImportResult: Equatable, Sendable {
    var added: [String]
    var overwritten: [String]
    var skipped: [TeamImportSkip]
    var warnings: [String]
}

struct TeamImportPreview: Equatable, Sendable {
    var changes: [TeamImportChange]
    var warnings: [String]
    /// Revision of the file the preview was computed against.
    var baseRevision: UInt64
    /// Candidate document; committed only if the file still has `baseRevision`.
    var document: SavedViewsDocument

    var result: TeamImportResult {
        var added: [String] = []
        var overwritten: [String] = []
        var skipped: [TeamImportSkip] = []
        for change in changes {
            switch change {
            case .added(let id): added.append(id)
            case .overwritten(let id): overwritten.append(id)
            case .skipped(let id, let reason): skipped.append(TeamImportSkip(viewID: id, reason: reason))
            }
        }
        return TeamImportResult(added: added, overwritten: overwritten, skipped: skipped, warnings: warnings)
    }

    var added: [String] { result.added }
    var overwritten: [String] { result.overwritten }
    var skipped: [TeamImportSkip] { result.skipped }
}

/// Team sharing: export a whitelisted subset of Search and Milestone views, and import a
/// package as a preview first so the user can see what would be added, replaced or
/// skipped before anything is written.
enum TeamViewsPackage {

    static let exportVersion = 1

    // MARK: - Export

    /// Fields a package may carry. Everything else (local pin, shortcut, refresh quota,
    /// reminder mode, scope, badge policy, notes, credentials) stays on the machine.
    static func export(_ document: SavedViewsDocument, viewIDs: [String]) throws -> Data {
        var exported: [SavedViewDefinition] = []
        for identifier in viewIDs {
            guard let view = document.view(id: identifier) else { continue }
            guard view.kind == .search || view.kind == .milestone else { continue }
            var copy = view
            copy.scope = .personal // not written; keeps the encoder honest
            copy.display.pinned = false
            copy.notifications = ViewNotificationSettings(mode: .off, triggers: [])
            copy.refreshPolicy = ViewRefreshPolicy()
            copy.isHidden = false
            exported.append(shippable(copy))
        }
        guard !exported.isEmpty else { throw TeamPackageError.nothingToExport }

        let package = SavedViewsDocument(version: exportVersion, badgePolicy: nil, views: exported)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(PackageEnvelope(views: package.views))
        } catch {
            throw TeamPackageError.encodingFailed
        }
    }

    /// The on-disk shape of a package: version + views only.
    private struct PackageEnvelope: Encodable {
        var version = TeamViewsPackage.exportVersion
        var views: [SavedViewDefinition]

        enum CodingKeys: String, CodingKey { case version, views }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            var array = container.nestedUnkeyedContainer(forKey: .views)
            for view in views {
                try array.encode(ShippedView(view: view))
            }
        }
    }

    /// Whitelisted view shape. Any field not listed here never reaches a package file.
    private struct ShippedView: Encodable {
        let view: SavedViewDefinition

        enum CodingKeys: String, CodingKey {
            case id, name, icon, kind, source, blockerRules, display
        }

        enum DisplayKeys: String, CodingKey {
            case groupBy, sortBy, defaultQuickFilters
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(view.id, forKey: .id)
            try container.encode(view.name, forKey: .name)
            try container.encodeIfPresent(view.icon, forKey: .icon)
            try container.encode(view.kind, forKey: .kind)
            try container.encode(view.source, forKey: .source)
            if !view.blockerRules.isEmpty {
                try container.encode(view.blockerRules, forKey: .blockerRules)
            }
            var display = container.nestedContainer(keyedBy: DisplayKeys.self, forKey: .display)
            try display.encode(view.display.groupBy, forKey: .groupBy)
            try display.encode(view.display.sortBy, forKey: .sortBy)
            if !view.display.defaultQuickFilters.isEmpty {
                try display.encode(view.display.defaultQuickFilters, forKey: .defaultQuickFilters)
            }
        }
    }

    // MARK: - Import

    /// Computes what an import would do, without writing anything.
    static func preview(_ data: Data, into document: SavedViewsDocument, baseRevision: UInt64) throws -> TeamImportPreview {
        let decoded: SavedViewsDecoded
        do {
            decoded = try SavedViewsDecoder.decode(data, duplicates: .fail, mode: .strict)
        } catch let error as SavedViewsDecodeError {
            throw TeamPackageError.invalidPackage(error)
        }
        guard decoded.document.version == exportVersion else {
            throw TeamPackageError.unsupportedVersion(decoded.document.version)
        }

        var candidate = document
        var changes: [TeamImportChange] = []
        var warnings = decoded.diagnostics.map(\.message)

        for incoming in decoded.document.views {
            guard incoming.kind == .search || incoming.kind == .milestone else {
                changes.append(.skipped(incoming.id, .unsupportedKind))
                continue
            }
            if BuiltinViews.isBuiltin(incoming.id) {
                changes.append(.skipped(incoming.id, .builtinConflict))
                continue
            }
            guard !incoming.name.isEmpty else {
                changes.append(.skipped(incoming.id, .invalidDefinition))
                continue
            }

            var imported = importedCopy(of: incoming)
            if let index = candidate.views.firstIndex(where: { $0.id == incoming.id }) {
                let existing = candidate.views[index]
                guard existing.scope == .teamImported, !existing.isBuiltin else {
                    changes.append(.skipped(incoming.id, .personalConflict))
                    continue
                }
                // Overwriting a team view keeps the local pin and visibility; reminders
                // are forced off for every imported view.
                imported.display.pinned = existing.display.pinned
                imported.isHidden = existing.isHidden
                candidate.views[index] = imported
                changes.append(.overwritten(incoming.id))
            } else {
                candidate.views.append(imported)
                changes.append(.added(incoming.id))
            }
        }

        return TeamImportPreview(
            changes: changes,
            warnings: warnings,
            baseRevision: baseRevision,
            document: candidate
        )
    }

    private static func importedCopy(of view: SavedViewDefinition) -> SavedViewDefinition {
        var copy = view
        copy.scope = .teamImported
        copy.display.pinned = false
        copy.isHidden = false
        copy.notifications = ViewNotificationSettings(mode: .off, triggers: [])
        copy.refreshPolicy = ViewRefreshPolicy(mode: .onDemand)
        return shippable(copy)
    }

    /// Drops anything that is not part of the shared contract, so an imported view can
    /// never carry personal state even if the package tried.
    private static func shippable(_ view: SavedViewDefinition) -> SavedViewDefinition {
        var copy = view
        copy.teamScope = nil
        copy.refreshPolicy = ViewRefreshPolicy(mode: copy.refreshPolicy.mode)
        return copy
    }
}

import CoreFoundation
import Foundation

/// `JSONSerialization` bridges JSON booleans and numbers onto the same `NSNumber`, so
/// `is Int`, `is Bool` and `as? Bool` all accept `true` as 1. These predicates read the
/// CoreFoundation type instead, which is the only reliable distinction in a decoded value.
enum JSONType {
    /// Only JSON `true`/`false`. `1`, `0` and `1.0` are numbers and are refused.
    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// A JSON number with an integral value. `1` and `1.0` both qualify, `true` never does.
    ///
    /// The conversion is exact on purpose: `Double(Int.max)` rounds up to 2^63, so a range
    /// check on `doubleValue` would let that value through and then wrap `intValue` to
    /// `Int.min`. Integers keep their exact 64-bit value, floats must round-trip exactly.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        // `int64Value` wraps 2^63 onto Int.min and `doubleValue` both rejects a valid Int.max
        // and drops the last digit of 2^53+1, so the decimal text is converted with a
        // failable parse instead.
        let text = number.stringValue
        if let exact = Int(text) { return exact }
        // `1.0` is still an integer; a fractional part is not, and an out-of-range value
        // stays unparsable.
        guard let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        var value = decimal
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        guard rounded == decimal else { return nil }
        return Int(NSDecimalNumber(decimal: rounded).stringValue)
    }
}

enum SavedViewsDecodeError: Error, Equatable {
    case notAnObject
    case missingVersion
    case invalidVersion
    /// A team package is all-or-nothing: two views claiming the same ID is a broken
    /// package, not something to resolve silently.
    case duplicateViews([String])
    case missingViews
    case invalidViews
    /// A whole team package is rejected when one of its views cannot be read.
    case invalidView(position: Int, violation: SavedViewsViewViolation)
}

/// Structured reason a view cannot be accepted. Settings can switch on it; the diagnostics
/// carry the human-readable text, and no wording change can alter what is accepted.
enum SavedViewsViewViolation: Equatable, Sendable {
    case notAnObject
    case missingID
    case invalidID(String)
    case missingKind
    case unknownKind(String)
    case missingName
    case nameTooLong(Int)
    case sourceNotAnObject
    case queryNotAString
    case missingSourceQuery
    case missingMilestoneBinding
    case invalidMilestoneBinding
    case unknownEnumValue(field: String, value: String)
    case wrongType(field: String)
    case numberOutOfRange(field: String, value: Int)

    var code: String {
        switch self {
        case .notAnObject: return "not_an_object"
        case .missingID: return "missing_id"
        case .invalidID: return "invalid_id"
        case .missingKind: return "missing_kind"
        case .unknownKind: return "unknown_kind"
        case .missingName: return "missing_name"
        case .nameTooLong: return "name_too_long"
        case .sourceNotAnObject: return "source_not_an_object"
        case .queryNotAString: return "query_not_a_string"
        case .missingSourceQuery: return "missing_source_query"
        case .missingMilestoneBinding: return "missing_milestone_binding"
        case .invalidMilestoneBinding: return "invalid_milestone_binding"
        case .unknownEnumValue: return "unknown_enum_value"
        case .wrongType: return "wrong_type"
        case .numberOutOfRange: return "number_out_of_range"
        }
    }
}

enum SavedViewsDecodeMode {
    /// `views.json`: keep what can be understood, drop the rest with a diagnostic.
    case tolerant
    /// Team package: any structural problem rejects the whole file.
    case strict
}

enum DuplicateViewPolicy {
    /// `views.json`: keep the first entry and drop later ones with a diagnostic.
    case keepFirst
    /// Team package: refuse the whole document.
    case fail
}

struct SavedViewsDecoded: Equatable {
    var document: SavedViewsDocument
    var diagnostics: [SavedViewsDiagnostic]
}

/// Tolerant, pure decoding of `views.json`, and strict decoding of team packages.
///
/// Two different contracts share this parser on purpose, with an explicit mode instead of
/// guessing from the diagnostics: the user's own file must survive one bad entry, while a
/// package is all-or-nothing. No mode ever invents a required structure.
enum SavedViewsDecoder {

    static func decode(
        _ data: Data,
        duplicates: DuplicateViewPolicy = .keepFirst,
        mode: SavedViewsDecodeMode = .tolerant
    ) throws -> SavedViewsDecoded {
        let strict = mode == .strict

        guard let root = try? JSONSerialization.jsonObject(with: data), let object = root as? [String: Any] else {
            throw SavedViewsDecodeError.notAnObject
        }
        guard let versionValue = object["version"] else {
            throw SavedViewsDecodeError.missingVersion
        }
        guard let version = JSONType.integer(versionValue), version > 0 else {
            throw SavedViewsDecodeError.invalidVersion
        }

        var diagnostics: [SavedViewsDiagnostic] = []

        let knownKeys: Set<String> = ["version", "badgePolicy", "views"]
        for key in object.keys where !knownKeys.contains(key) {
            diagnostics.append(SavedViewsDiagnostic("Ignoring unknown top-level field \(key)."))
        }

        if strict, let rawViews = object["views"], !(rawViews is [Any]) {
            throw SavedViewsDecodeError.invalidViews
        }
        if strict, object["views"] == nil {
            throw SavedViewsDecodeError.missingViews
        }

        var badgePolicy: BadgePolicy?
        if let rawPolicy = object["badgePolicy"] {
            if let policyObject = rawPolicy as? [String: Any] {
                badgePolicy = decodeBadgePolicy(policyObject, diagnostics: &diagnostics)
            } else if strict {
                throw SavedViewsDecodeError.invalidView(position: 0, violation: .notAnObject)
            } else {
                diagnostics.append(SavedViewsDiagnostic("badgePolicy is not an object; treated as not configured."))
            }
        }

        var views: [SavedViewDefinition] = []
        if let rawViews = object["views"], let array = rawViews as? [Any] {
            if case .fail = duplicates {
                // Reject before any partial work so the caller sees every offender.
                var duplicateIDs = Set<String>()
                var seenIDs = Set<String>()
                for element in array {
                    guard let viewObject = element as? [String: Any],
                          let identifier = viewObject["id"] as? String else { continue }
                    if !seenIDs.insert(identifier).inserted { duplicateIDs.insert(identifier) }
                }
                if !duplicateIDs.isEmpty { throw SavedViewsDecodeError.duplicateViews(duplicateIDs.sorted()) }
            }

            var seen = Set<String>()
            for (index, element) in array.enumerated() {
                guard let viewObject = element as? [String: Any] else {
                    if strict {
                        throw SavedViewsDecodeError.invalidView(position: index, violation: .notAnObject)
                    }
                    diagnostics.append(SavedViewsDiagnostic("View #\(index + 1) is not an object; skipped."))
                    continue
                }

                var violations: [SavedViewsViewViolation] = []
                let view = decodeView(viewObject, index: index, diagnostics: &diagnostics, violations: &violations)

                if strict, let first = violations.first {
                    throw SavedViewsDecodeError.invalidView(position: index, violation: first)
                }
                guard let view else { continue }

                guard seen.insert(view.id).inserted else {
                    if case .fail = duplicates {
                        throw SavedViewsDecodeError.duplicateViews([view.id])
                    }
                    diagnostics.append(SavedViewsDiagnostic("Duplicate view ID \(view.id); the first one is kept.", viewID: view.id))
                    continue
                }
                views.append(view)
            }
        } else if object["views"] != nil, !strict {
            diagnostics.append(SavedViewsDiagnostic("views is not an array; treated as empty."))
        }

        return SavedViewsDecoded(
            document: SavedViewsDocument(version: version, badgePolicy: badgePolicy, views: views),
            diagnostics: diagnostics
        )
    }

    // MARK: - Pieces

    private static func decodeBadgePolicy(_ object: [String: Any], diagnostics: inout [SavedViewsDiagnostic]) -> BadgePolicy {
        var ids: [String] = []
        if let rawIDs = object["includeViewIds"] {
            if let array = rawIDs as? [String] {
                ids = array
            } else if let array = rawIDs as? [Any] {
                ids = array.compactMap { $0 as? String }
                if ids.count != array.count {
                    diagnostics.append(SavedViewsDiagnostic("badgePolicy.includeViewIds contains non-string entries; they were ignored."))
                }
            } else {
                diagnostics.append(SavedViewsDiagnostic("badgePolicy.includeViewIds is not an array; treated as empty."))
            }
        }
        let mode = enumOrFallback(
            object["countMode"],
            as: BadgeCountMode.self,
            fallback: .default,
            label: "badgePolicy.countMode",
            diagnostics: &diagnostics
        )
        return BadgePolicy(includeViewIds: ids, countMode: mode)
    }

    /// Decodes one view. `violations` collects everything that makes the entry unusable or
    /// untrustworthy; the strict caller rejects the package on the first one, and the
    /// tolerant caller has already been told why through `diagnostics`.
    private static func decodeView(
        _ object: [String: Any],
        index: Int,
        diagnostics: inout [SavedViewsDiagnostic],
        violations: inout [SavedViewsViewViolation]
    ) -> SavedViewDefinition? {
        let rawIdentifier = object["id"]
        if rawIdentifier != nil, !(rawIdentifier is String) {
            diagnostics.append(SavedViewsDiagnostic("View #\(index + 1): id is not a string.", viewID: nil))
            violations.append(.wrongType(field: "id"))
            return nil
        }
        let identifier = (object["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !identifier.isEmpty else {
            diagnostics.append(SavedViewsDiagnostic("View #\(index + 1) has no id; skipped."))
            violations.append(.missingID)
            return nil
        }
        guard identifier.range(of: SavedViewDefinition.idPattern, options: .regularExpression) != nil else {
            diagnostics.append(SavedViewsDiagnostic("View ID \(identifier) does not match the naming rules; skipped.", viewID: identifier))
            violations.append(.invalidID(identifier))
            return nil
        }
        guard let kind = enumOrNil(
            object["kind"],
            as: SavedViewKind.self,
            label: "kind",
            viewID: identifier,
            diagnostics: &diagnostics
        ) else {
            diagnostics.append(SavedViewsDiagnostic("View \(identifier) has a missing or unknown kind; skipped.", viewID: identifier))
            violations.append(.missingKind)
            return nil
        }

        if let rawName = object["name"], !(rawName is String) {
            diagnostics.append(SavedViewsDiagnostic("View \(identifier): name is not a string.", viewID: identifier))
            violations.append(.wrongType(field: "name"))
            return nil
        }
        let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty {
            diagnostics.append(SavedViewsDiagnostic("View \(identifier) has a missing name; skipped.", viewID: identifier))
            violations.append(.missingName)
            return nil
        }
        if name.count > SavedViewDefinition.nameLengthRange.upperBound {
            diagnostics.append(SavedViewsDiagnostic("View \(identifier) has a name longer than \(SavedViewDefinition.nameLengthRange.upperBound); skipped.", viewID: identifier))
            violations.append(.nameTooLong(name.count))
            return nil
        }

        // `source` is required by kind, and its type must match what the kind promises.
        var source = SavedViewSource()
        if let rawSource = object["source"] {
            guard let sourceObject = rawSource as? [String: Any] else {
                diagnostics.append(SavedViewsDiagnostic("View \(identifier): source is not an object.", viewID: identifier))
                violations.append(.sourceNotAnObject)
                return nil
            }
            if let rawQuery = sourceObject["query"] {
                guard let query = rawQuery as? String else {
                    diagnostics.append(SavedViewsDiagnostic("View \(identifier): source.query is not a string.", viewID: identifier))
                    violations.append(.queryNotAString)
                    return nil
                }
                source.query = query.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            }
            if let rawMilestone = sourceObject["milestone"] {
                guard let milestoneObject = rawMilestone as? [String: Any] else {
                    diagnostics.append(SavedViewsDiagnostic("View \(identifier): source.milestone is not an object.", viewID: identifier))
                    violations.append(.wrongType(field: "source.milestone"))
                    return nil
                }
                let decoded = decodeMilestone(milestoneObject, viewID: identifier, diagnostics: &diagnostics)
                if let violation = decoded.violation {
                    violations.append(violation)
                    return nil
                }
                source.milestone = decoded.binding
            }
        }
        switch kind {
        case .search where source.query == nil:
            diagnostics.append(SavedViewsDiagnostic("View \(identifier) is a search view without source.query.", viewID: identifier))
            violations.append(.missingSourceQuery)
            return nil
        case .milestone where source.milestone == nil:
            diagnostics.append(SavedViewsDiagnostic("View \(identifier) is a milestone view without source.milestone.", viewID: identifier))
            violations.append(.missingMilestoneBinding)
            return nil
        default:
            break
        }

        var icon: String?
        if let rawIcon = object["icon"] {
            guard let value = rawIcon as? String else {
                diagnostics.append(SavedViewsDiagnostic("View \(identifier): icon is not a string.", viewID: identifier))
                violations.append(.wrongType(field: "icon"))
                return nil
            }
            icon = value
        }

        var blockerRules = ViewBlockerRules()
        // Unknown keys inside blockerRules are ignored on purpose: a newer app may ship a
        // rule this build does not know, and the shared view stays usable either way.
        if let rawRules = object["blockerRules"] {
            let decoded: ViewBlockerRules?
            if let data = try? JSONSerialization.data(withJSONObject: rawRules) {
                decoded = try? JSONDecoder().decode(ViewBlockerRules.self, from: data)
            } else {
                decoded = nil
            }
            if let decoded {
                blockerRules = decoded
            } else {
                // Every rule is optional, so a failure here is always a type problem in a
                // known field; a package may not silently fall back to the defaults.
                diagnostics.append(SavedViewsDiagnostic("View \(identifier) has unreadable blockerRules; defaults applied.", viewID: identifier))
                violations.append(.wrongType(field: "blockerRules"))
                return nil
            }
        }

        var display = ViewDisplay()
        if let rawDisplay = object["display"] {
            guard let displayObject = rawDisplay as? [String: Any] else {
                diagnostics.append(SavedViewsDiagnostic("View \(identifier): display is not an object.", viewID: identifier))
                violations.append(.wrongType(field: "display"))
                return nil
            }
            if let rawPinned = displayObject["pinToMenuBar"] {
                guard let pinned = JSONType.boolean(rawPinned) else {
                    diagnostics.append(SavedViewsDiagnostic("View \(identifier): display.pinToMenuBar is not a boolean.", viewID: identifier))
                    violations.append(.wrongType(field: "display.pinToMenuBar"))
                    return nil
                }
                display.pinned = pinned
            }
            let groupBy = enumOrFallback(
                displayObject["groupBy"], as: ViewGroupBy.self, fallback: .default,
                label: "display.groupBy", viewID: identifier, diagnostics: &diagnostics
            )
            let sortBy = enumOrFallback(
                displayObject["sortBy"], as: ViewSortBy.self, fallback: .default,
                label: "display.sortBy", viewID: identifier, diagnostics: &diagnostics
            )
            display.groupBy = groupBy
            display.sortBy = sortBy
            if let filterProblem = enumViolation(displayObject["groupBy"], as: ViewGroupBy.self, field: "display.groupBy") {
                violations.append(filterProblem)
            }
            if let filterProblem = enumViolation(displayObject["sortBy"], as: ViewSortBy.self, field: "display.sortBy") {
                violations.append(filterProblem)
            }
            if let rawFilters = displayObject["defaultQuickFilters"] {
                if let array = rawFilters as? [Any] {
                    var filters: [ViewQuickFilter] = []
                    for element in array {
                        if let filter = enumOrNil(
                            element, as: ViewQuickFilter.self,
                            label: "display.defaultQuickFilters", viewID: identifier, diagnostics: &diagnostics
                        ) {
                            filters.append(filter)
                        } else {
                            violations.append(.unknownEnumValue(field: "display.defaultQuickFilters", value: "\(element)"))
                        }
                    }
                    display.defaultQuickFilters = filters
                } else {
                    violations.append(.wrongType(field: "display.defaultQuickFilters"))
                }
            }
            if displayObject["shortcutIndex"] != nil {
                diagnostics.append(SavedViewsDiagnostic("View \(identifier): display.shortcutIndex is ignored, shortcuts follow the pin order.", viewID: identifier))
            }
        }

        var refreshPolicy = ViewRefreshPolicy()
        if let rawRefresh = object["refreshPolicy"] {
            guard let refreshObject = rawRefresh as? [String: Any] else {
                diagnostics.append(SavedViewsDiagnostic("View \(identifier): refreshPolicy is not an object.", viewID: identifier))
                violations.append(.wrongType(field: "refreshPolicy"))
                return nil
            }
            refreshPolicy.mode = enumOrFallback(
                refreshObject["mode"], as: ViewRefreshMode.self, fallback: .default,
                label: "refreshPolicy.mode", viewID: identifier, diagnostics: &diagnostics
            )
            if let value = refreshObject["mode"], let violation = enumViolation(value, as: ViewRefreshMode.self, field: "refreshPolicy.mode") {
                violations.append(violation)
            }
            if let rawInterval = refreshObject["intervalSeconds"] {
                guard let interval = JSONType.integer(rawInterval) else {
                    violations.append(.wrongType(field: "refreshPolicy.intervalSeconds"))
                    return nil
                }
                if interval < ViewRefreshPolicy.minimumIntervalSeconds {
                    diagnostics.append(SavedViewsDiagnostic(
                        "View \(identifier): intervalSeconds=\(interval) is below the minimum, using \(ViewRefreshPolicy.minimumIntervalSeconds).",
                        viewID: identifier
                    ))
                    violations.append(.numberOutOfRange(field: "refreshPolicy.intervalSeconds", value: interval))
                    refreshPolicy.intervalSeconds = ViewRefreshPolicy.minimumIntervalSeconds
                } else {
                    refreshPolicy.intervalSeconds = interval
                }
            }
            if let rawMaxItems = refreshObject["maxItems"] {
                guard let maxItems = JSONType.integer(rawMaxItems) else {
                    violations.append(.wrongType(field: "refreshPolicy.maxItems"))
                    return nil
                }
                let range = ViewRefreshPolicy.maxItemsRange
                if range.contains(maxItems) {
                    refreshPolicy.maxItems = maxItems
                } else {
                    let clamped = min(max(maxItems, range.lowerBound), range.upperBound)
                    diagnostics.append(SavedViewsDiagnostic(
                        "View \(identifier): maxItems=\(maxItems) is out of range, using \(clamped).",
                        viewID: identifier
                    ))
                    violations.append(.numberOutOfRange(field: "refreshPolicy.maxItems", value: maxItems))
                    refreshPolicy.maxItems = clamped
                }
            }
        }

        var notifications = ViewNotificationSettings()
        if let rawNotifications = object["notifications"] {
            guard let notificationObject = rawNotifications as? [String: Any] else {
                diagnostics.append(SavedViewsDiagnostic("View \(identifier): notifications is not an object.", viewID: identifier))
                violations.append(.wrongType(field: "notifications"))
                return nil
            }
            notifications.mode = enumOrFallback(
                notificationObject["mode"], as: ViewNotificationMode.self, fallback: .default,
                label: "notifications.mode", viewID: identifier, diagnostics: &diagnostics
            )
            if let value = notificationObject["mode"], let violation = enumViolation(value, as: ViewNotificationMode.self, field: "notifications.mode") {
                violations.append(violation)
            }
            if let rawTriggers = notificationObject["triggers"] {
                guard let array = rawTriggers as? [Any] else {
                    violations.append(.wrongType(field: "notifications.triggers"))
                    return nil
                }
                var triggers: [ViewNotificationTrigger] = []
                for element in array {
                    if let trigger = enumOrNil(
                        element, as: ViewNotificationTrigger.self,
                        label: "notifications.triggers", viewID: identifier, diagnostics: &diagnostics
                    ) {
                        triggers.append(trigger)
                    } else {
                        violations.append(.unknownEnumValue(field: "notifications.triggers", value: "\(element)"))
                    }
                }
                notifications.triggers = triggers
            }
        }

        let scope = enumOrFallback(
            object["scope"], as: SavedViewScope.self, fallback: .personal,
            label: "scope", viewID: identifier, diagnostics: &diagnostics
        )
        if let value = object["scope"], let violation = enumViolation(value, as: SavedViewScope.self, field: "scope") {
            violations.append(violation)
        }
        var teamScope: SavedViewTeamScope?
        if let rawTeamScope = object["teamScope"] {
            guard let teamScopeObject = rawTeamScope as? [String: Any],
                  let org = teamScopeObject["org"] as? String,
                  let teamSlug = teamScopeObject["teamSlug"] as? String,
                  !org.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !teamSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                diagnostics.append(SavedViewsDiagnostic(
                    "View \(identifier): teamScope needs a non-empty org and teamSlug.",
                    viewID: identifier
                ))
                violations.append(.wrongType(field: "teamScope"))
                return nil
            }
            teamScope = SavedViewTeamScope(
                org: org.trimmingCharacters(in: .whitespacesAndNewlines),
                teamSlug: teamSlug.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        var isHidden = false
        if let rawHidden = object["isHidden"] {
            guard let hidden = JSONType.boolean(rawHidden) else {
                violations.append(.wrongType(field: "isHidden"))
                return nil
            }
            isHidden = hidden
        }

        return SavedViewDefinition(
            id: identifier,
            name: name,
            icon: icon,
            kind: kind,
            scope: scope,
            source: source,
            blockerRules: blockerRules,
            display: display,
            refreshPolicy: refreshPolicy,
            notifications: notifications,
            isHidden: isHidden,
            teamScope: teamScope
        )
    }

    private static func decodeMilestone(
        _ object: [String: Any],
        viewID: String,
        diagnostics: inout [SavedViewsDiagnostic]
    ) -> (binding: MilestoneBinding?, violation: SavedViewsViewViolation?) {
        for (field, isValid) in [
            ("repo", object["repo"] == nil || object["repo"] is String),
            ("title", object["title"] == nil || object["title"] is String),
            ("number", object["number"] == nil || JSONType.integer(object["number"]) != nil),
            ("includeMerged", object["includeMerged"] == nil || JSONType.boolean(object["includeMerged"]) != nil),
            ("additionalQuery", object["additionalQuery"] == nil || object["additionalQuery"] is String)
        ] where !isValid {
            diagnostics.append(SavedViewsDiagnostic("View \(viewID): source.milestone.\(field) has the wrong type.", viewID: viewID))
            return (nil, .wrongType(field: "source.milestone.\(field)"))
        }

        guard let repo = object["repo"] as? String,
              repo.split(separator: "/").count == 2,
              let title = (object["title"] as? String)?.nilIfBlank else {
            diagnostics.append(SavedViewsDiagnostic("View \(viewID): source.milestone needs a valid repo and title; ignored.", viewID: viewID))
            return (nil, .invalidMilestoneBinding)
        }
        return (
            MilestoneBinding(
                repo: repo,
                title: title,
                number: JSONType.integer(object["number"]),
                includeMerged: JSONType.boolean(object["includeMerged"]) ?? true,
                additionalQuery: (object["additionalQuery"] as? String)?.nilIfBlank
            ),
            nil
        )
    }

    // MARK: - Scalar helpers

    /// Known raw value -> it; unknown or missing -> the default, with a diagnostic only
    /// when the value was present but unrecognised.
    private static func enumOrFallback<T: RawRepresentable>(
        _ value: Any?,
        as type: T.Type,
        fallback: T,
        label: String,
        viewID: String? = nil,
        diagnostics: inout [SavedViewsDiagnostic]
    ) -> T where T.RawValue == String {
        guard let value else { return fallback }
        guard let raw = value as? String else {
            diagnostics.append(SavedViewsDiagnostic("\(label) is not a string; using the default \(fallback.rawValue).", viewID: viewID))
            return fallback
        }
        guard let decoded = T(rawValue: raw) else {
            diagnostics.append(SavedViewsDiagnostic("\(label) has the unknown value \(raw); using the default \(fallback.rawValue).", viewID: viewID))
            return fallback
        }
        return decoded
    }

    /// For required elements (a view's kind, one quick filter, one trigger): unknown or
    /// missing means "skip this element", never silently invent a value.
    private static func enumOrNil<T: RawRepresentable>(
        _ value: Any?,
        as type: T.Type,
        label: String,
        viewID: String? = nil,
        diagnostics: inout [SavedViewsDiagnostic]
    ) -> T? where T.RawValue == String {
        guard let raw = value as? String else { return nil }
        guard let decoded = T(rawValue: raw) else {
            diagnostics.append(SavedViewsDiagnostic("\(label) has the unknown value \(raw); ignored.", viewID: viewID))
            return nil
        }
        return decoded
    }

    /// Non-nil when the value is present but is not a known case, so the strict caller can
    /// reject it without inspecting diagnostic text.
    private static func enumViolation<T: RawRepresentable>(
        _ value: Any?,
        as type: T.Type,
        field: String
    ) -> SavedViewsViewViolation? where T.RawValue == String {
        guard let value else { return nil }
        guard let raw = value as? String, T(rawValue: raw) != nil else {
            return .unknownEnumValue(field: field, value: "\(value)")
        }
        return nil
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

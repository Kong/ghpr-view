import Foundation

// MARK: - Profiles and Team Ops · CLI surface (pure)
//
// Contract: `#ghpr` v2.10 §5.1–§5.5. Parsing and rendering only: no socket, no clock, no store.
// The executor sends `request(for:)` and hands the response back to `render(_:for:)`, exactly
// like the Saved Views CLI, so every rule below is testable without an app running.

enum ProfileCLICommand: Equatable, Sendable {
    case list(json: Bool)
    /// `expectedRevision` is the caller's own pin. When it is absent the executor retries once
    /// with the revision a conflict reported (§5.4) — a person typing `ghpr profile use x` should
    /// not have to read a revision number to switch profiles.
    case use(profileID: String, expectedRevision: UInt64?, json: Bool)
    case teamLoad(json: Bool)
    case teamBottlenecks(json: Bool)
    /// `ghpr profile create`. The draft fields travel as they were typed; the store decides
    /// whether they describe a profile.
    case create(
        id: String,
        name: String,
        kind: ProfileKind,
        icon: String?,
        accent: String?,
        notificationMode: NotificationMode,
        members: [String],
        expectedRevision: UInt64?,
        json: Bool
    )
    /// `ghpr profile edit`. A field left out keeps the value the profile already has.
    case edit(
        profileID: String,
        name: String?,
        icon: String?,
        accent: String?,
        notificationMode: NotificationMode?,
        expectedRevision: UInt64?,
        json: Bool
    )
    /// `ghpr profile import <path|->`. The path is read by the executor; parsing stays pure.
    case importPackage(path: String, expectedRevision: UInt64?, json: Bool)
    /// `ghpr profile apply <path|-> --id <id> --revision N [--dry-run] [--json]`. Replaces the
    /// whole configuration of one profile from the package `export` produces. The revision is
    /// mandatory and never inferred or retried: the caller showed the person a preview of this
    /// configuration against one revision, and that is the only state it may land on.
    case apply(
        path: String,
        profileID: String,
        expectedRevision: UInt64,
        dryRun: Bool,
        json: Bool
    )
    case export(profileID: String, output: String?, json: Bool)
}

enum ProfileCLIError: Error, Equatable {
    case usage(String)
    /// `-h`/`--help` in an option position. Not a usage failure: the executor prints `usage` on
    /// stdout and exits 0 without touching the socket.
    case help

    var message: String {
        switch self {
        case .usage(let message): return message
        case .help: return ProfileCLI.usage
        }
    }
}

enum ProfileCLI {

    static let usage = """
    ghpr profile list [--json]
    ghpr profile use <profile-id> [--revision N] [--json]
    ghpr profile create --id <profile-id> --name <name> [--kind personal|team]
                        [--icon X] [--accent #RRGGBB] [--notification-mode normal|focus_mute]
                        [--member login]... [--revision N] [--json]
    ghpr profile edit <profile-id> [--name <name>] [--icon X] [--accent #RRGGBB]
                      [--notification-mode normal|focus_mute] [--revision N] [--json]
    ghpr profile export <profile-id> [--output <path|->] [--json]
    ghpr profile import <path|-> [--revision N] [--json]
    ghpr profile apply <path|-> --id <profile-id> --revision N [--dry-run] [--json]
    ghpr team load [--json]
    ghpr team bottlenecks [--json]
    """

    /// `arguments` excludes the program name and the family word (`profile`, `team`).
    static func parse(family: String, arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        if rest.first == "-h" || rest.first == "--help" { throw ProfileCLIError.help }
        guard let subcommand = rest.first, !subcommand.hasPrefix("--") else {
            throw ProfileCLIError.usage("\(family) requires a subcommand.\n\n\(usage)")
        }
        rest.removeFirst()
        switch (family, subcommand) {
        case ("profile", "list"):
            return .list(json: try parseJSONFlag(rest, context: "profile list"))
        case ("profile", "use"):
            return try parseUse(rest)
        case ("profile", "create"):
            return try parseCreate(rest)
        case ("profile", "edit"):
            return try parseEdit(rest)
        case ("profile", "export"):
            return try parseExport(rest)
        case ("profile", "import"):
            return try parseImport(rest)
        case ("profile", "apply"):
            return try parseApply(rest)
        case ("team", "load"):
            return .teamLoad(json: try parseJSONFlag(rest, context: "team load"))
        case ("team", "bottlenecks"):
            return .teamBottlenecks(json: try parseJSONFlag(rest, context: "team bottlenecks"))
        default:
            throw ProfileCLIError.usage("Unknown command: \(family) \(subcommand)\n\n\(usage)")
        }
    }

    private static func parseJSONFlag(_ arguments: [String], context: String) throws -> Bool {
        var json = false
        for argument in arguments {
            if argument == "-h" || argument == "--help" { throw ProfileCLIError.help }
            guard argument == "--json" else {
                throw ProfileCLIError.usage("Unknown option for \(context): \(argument)")
            }
            json = true
        }
        return json
    }

    private static func parseUse(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        if rest.first == "-h" || rest.first == "--help" { throw ProfileCLIError.help }
        guard let profileID = rest.first, !profileID.hasPrefix("--") else {
            throw ProfileCLIError.usage("profile use requires a profile id.\n\n\(usage)")
        }
        rest.removeFirst()
        var revision: UInt64?
        var json = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "-h", "--help":
                throw ProfileCLIError.help
            case "--json":
                json = true
            case "--revision":
                guard let raw = rest.first else {
                    throw ProfileCLIError.usage("--revision requires a value")
                }
                rest.removeFirst()
                guard let parsed = UInt64(raw) else {
                    throw ProfileCLIError.usage("--revision requires a non-negative number")
                }
                revision = parsed
            default:
                throw ProfileCLIError.usage("Unknown option for profile use: \(flag)")
            }
        }
        return .use(profileID: profileID, expectedRevision: revision, json: json)
    }

    private static func parseCreate(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        var id: String?
        var name: String?
        var kind = ProfileKind.personal
        var icon: String?
        var accent: String?
        var mode = NotificationMode.normal
        var members: [String] = []
        var revision: UInt64?
        var json = false

        func value(for flag: String) throws -> String {
            guard let next = rest.first else {
                throw ProfileCLIError.usage("\(flag) requires a value")
            }
            rest.removeFirst()
            return next
        }

        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "-h", "--help":
                throw ProfileCLIError.help
            case "--json":
                json = true
            case "--id":
                id = try value(for: flag)
            case "--name":
                name = try value(for: flag)
            case "--kind":
                let raw = try value(for: flag)
                guard let parsed = ProfileKind(rawValue: raw) else {
                    throw ProfileCLIError.usage(
                        "--kind must be 'personal' or 'team', not '\(raw)'"
                    )
                }
                kind = parsed
            case "--icon":
                icon = try value(for: flag)
            case "--accent":
                accent = try value(for: flag)
            case "--notification-mode":
                let raw = try value(for: flag)
                guard let parsed = NotificationMode(rawValue: raw) else {
                    throw ProfileCLIError.usage(
                        "--notification-mode must be 'normal' or 'focus_mute', not '\(raw)'"
                    )
                }
                mode = parsed
            case "--member":
                let login = try value(for: flag)
                guard !login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ProfileCLIError.usage("--member requires a login")
                }
                members.append(login)
            case "--revision":
                let raw = try value(for: flag)
                guard let parsed = UInt64(raw) else {
                    throw ProfileCLIError.usage("--revision requires a non-negative number")
                }
                revision = parsed
            default:
                throw ProfileCLIError.usage("Unknown option for profile create: \(flag)")
            }
        }

        guard let id, !id.isEmpty else {
            throw ProfileCLIError.usage("profile create requires --id.\n\n\(usage)")
        }
        guard let name else {
            throw ProfileCLIError.usage("profile create requires --name.\n\n\(usage)")
        }
        return .create(
            id: id,
            name: name,
            kind: kind,
            icon: icon,
            accent: accent,
            notificationMode: mode,
            members: members,
            expectedRevision: revision,
            json: json
        )
    }

    private static func parseEdit(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        if rest.first == "-h" || rest.first == "--help" { throw ProfileCLIError.help }
        guard let profileID = rest.first, !profileID.hasPrefix("-") else {
            throw ProfileCLIError.usage("profile edit requires a profile id.\n\n\(usage)")
        }
        rest.removeFirst()
        var name: String?
        var icon: String?
        var accent: String?
        var mode: NotificationMode?
        var revision: UInt64?
        var json = false

        func value(for flag: String) throws -> String {
            guard let next = rest.first else {
                throw ProfileCLIError.usage("\(flag) requires a value")
            }
            rest.removeFirst()
            return next
        }

        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "-h", "--help":
                throw ProfileCLIError.help
            case "--json":
                json = true
            case "--name":
                name = try value(for: flag)
            case "--icon":
                icon = try value(for: flag)
            case "--accent":
                accent = try value(for: flag)
            case "--notification-mode":
                let raw = try value(for: flag)
                guard let parsed = NotificationMode(rawValue: raw) else {
                    throw ProfileCLIError.usage(
                        "--notification-mode must be 'normal' or 'focus_mute', not '\(raw)'"
                    )
                }
                mode = parsed
            case "--revision":
                let raw = try value(for: flag)
                guard let parsed = UInt64(raw) else {
                    throw ProfileCLIError.usage("--revision requires a non-negative number")
                }
                revision = parsed
            default:
                throw ProfileCLIError.usage("Unknown option for profile edit: \(flag)")
            }
        }

        return .edit(
            profileID: profileID,
            name: name,
            icon: icon,
            accent: accent,
            notificationMode: mode,
            expectedRevision: revision,
            json: json
        )
    }

    private static func parseExport(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        if rest.first == "-h" || rest.first == "--help" { throw ProfileCLIError.help }
        guard let profileID = rest.first, !profileID.hasPrefix("-") else {
            throw ProfileCLIError.usage("profile export requires a profile id.\n\n\(usage)")
        }
        rest.removeFirst()
        var output: String?
        var json = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "-h", "--help":
                throw ProfileCLIError.help
            case "--json":
                json = true
            case "--output":
                guard let next = rest.first else {
                    throw ProfileCLIError.usage("--output requires a path, or - for stdout")
                }
                rest.removeFirst()
                output = next
            default:
                throw ProfileCLIError.usage("Unknown option for profile export: \(flag)")
            }
        }
        return .export(profileID: profileID, output: output, json: json)
    }

    private static func parseImport(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        if rest.first == "-h" || rest.first == "--help" { throw ProfileCLIError.help }
        guard let path = rest.first, !path.hasPrefix("--") else {
            throw ProfileCLIError.usage("profile import requires a path, or - for stdin.\n\n\(usage)")
        }
        rest.removeFirst()
        var revision: UInt64?
        var json = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "-h", "--help":
                throw ProfileCLIError.help
            case "--json":
                json = true
            case "--revision":
                guard let raw = rest.first else {
                    throw ProfileCLIError.usage("--revision requires a value")
                }
                rest.removeFirst()
                guard let parsed = UInt64(raw) else {
                    throw ProfileCLIError.usage("--revision requires a non-negative number")
                }
                revision = parsed
            default:
                throw ProfileCLIError.usage("Unknown option for profile import: \(flag)")
            }
        }
        return .importPackage(path: path, expectedRevision: revision, json: json)
    }

    private static func parseApply(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        if rest.first == "-h" || rest.first == "--help" { throw ProfileCLIError.help }
        guard let path = rest.first, !path.hasPrefix("--") else {
            throw ProfileCLIError.usage("profile apply requires a path, or - for stdin.\n\n\(usage)")
        }
        rest.removeFirst()
        var id: String?
        var revision: UInt64?
        var dryRun = false
        var json = false
        func value(for flag: String) throws -> String {
            guard let next = rest.first else {
                throw ProfileCLIError.usage("\(flag) requires a value")
            }
            rest.removeFirst()
            return next
        }
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "-h", "--help":
                throw ProfileCLIError.help
            case "--json":
                json = true
            case "--dry-run":
                dryRun = true
            case "--id":
                id = try value(for: flag)
            case "--revision":
                let raw = try value(for: flag)
                guard let parsed = UInt64(raw) else {
                    throw ProfileCLIError.usage("--revision requires a non-negative number")
                }
                revision = parsed
            default:
                throw ProfileCLIError.usage("Unknown option for profile apply: \(flag)")
            }
        }
        guard let id, !id.isEmpty else {
            throw ProfileCLIError.usage("profile apply requires --id.\n\n\(usage)")
        }
        guard let revision else {
            throw ProfileCLIError.usage(
                "profile apply requires --revision: the revision the preview was made against.\n\n\(usage)"
            )
        }
        return .apply(
            path: path,
            profileID: id,
            expectedRevision: revision,
            dryRun: dryRun,
            json: json
        )
    }

    // MARK: - Request mapping

    /// - Parameter packageText: the contents of the file `profile import` was given. The executor
    ///   reads it, because parsing this surface stays free of file I/O.
    static func request(for command: ProfileCLICommand, packageText: String? = nil) -> LocalAPIRequest {
        switch command {
        case .list:
            return LocalAPIRequest(command: .profilesList)
        case .use(let profileID, let expectedRevision, _):
            return LocalAPIRequest(
                command: .profileUse,
                profileID: profileID,
                expectedRevision: expectedRevision
            )
        case .teamLoad:
            return LocalAPIRequest(command: .teamLoad)
        case .teamBottlenecks:
            return LocalAPIRequest(command: .teamBottlenecks)
        case .create(let id, let name, let kind, let icon, let accent, let mode, let members, let revision, _):
            return LocalAPIRequest(
                command: .profileCreate,
                profileID: id,
                expectedRevision: revision,
                profileName: name,
                profileKind: kind.rawValue,
                profileIcon: icon,
                profileAccent: accent,
                profileNotificationMode: mode.rawValue,
                profileMembers: members
            )
        case .edit(let id, let name, let icon, let accent, let mode, let revision, _):
            return LocalAPIRequest(
                command: .profileUpdate,
                profileID: id,
                expectedRevision: revision,
                profileName: name,
                profileIcon: icon,
                profileAccent: accent,
                profileNotificationMode: mode?.rawValue
            )
        case .importPackage(_, let expectedRevision, _):
            return LocalAPIRequest(
                command: .profileImport,
                expectedRevision: expectedRevision,
                package: packageText
            )
        case .apply(_, let profileID, let expectedRevision, let dryRun, _):
            return LocalAPIRequest(
                command: .profileApply,
                profileID: profileID,
                expectedRevision: expectedRevision,
                package: packageText,
                dryRun: dryRun ? true : nil
            )
        case .export(let id, _, _):
            return LocalAPIRequest(command: .profileExport, profileID: id)
        }
    }

    /// The revision to retry a refused `use` with, or `nil` when the failure is not a conflict.
    /// Reading it from the response is the point: re-reading the file would reopen the window
    /// the store's locked compare-and-swap exists to close.
    static func retryRevision(for response: LocalAPIResponse) -> UInt64? {
        guard response.error?.code == LocalAPIErrorCode.profileRevisionConflict.rawValue else {
            return nil
        }
        return response.error?.details?.revision
    }

    // MARK: - Rendering

    static func render(_ response: LocalAPIResponse, for command: ProfileCLICommand) throws
        -> String
    {
        switch command {
        case .list(let json):
            return try renderList(response, json: json)
        case .use(let profileID, let expectedRevision, let json):
            return try renderUse(
                response,
                profileID: profileID,
                expectedRevision: expectedRevision,
                json: json
            )
        case .teamLoad(let json), .teamBottlenecks(let json):
            return try renderTeam(response, json: json)
        case .create(let id, _, _, _, _, _, _, _, let json):
            return try renderWritten(response, id: id, verb: "Created", json: json)
        case .edit(let id, _, _, _, _, _, let json):
            return try renderWritten(response, id: id, verb: "Updated", json: json)
        case .importPackage(_, _, let json):
            return try renderImport(response, json: json)
        case .apply(_, let profileID, let expectedRevision, let dryRun, let json):
            return try renderApply(
                response,
                profileID: profileID,
                expectedRevision: expectedRevision,
                dryRun: dryRun,
                json: json
            )
        case .export(_, _, let json):
            return try renderExport(response, json: json)
        }
    }

    /// A create or an edit answers with the whole file, like `use`: the revision moved, and a
    /// caller that is going to write again needs the new one, not just a confirmation.
    private static func renderWritten(
        _ response: LocalAPIResponse,
        id: String,
        verb: String,
        json: Bool
    ) throws -> String {
        let payload = try profilesPayload(response)
        if json { return try encodeProfilesJSON(payload) }
        return "\(verb) \(id) (revision \(payload.revision))."
    }

    private static func renderImport(_ response: LocalAPIResponse, json: Bool) throws -> String {
        let payload = try profilesPayload(response)
        guard let importedID = response.importedProfileID else {
            throw SavedViewCLI.SavedViewCLIRenderError.missingPayload("importedProfileID")
        }
        if json {
            var object = try profilesJSONObject(payload)
            object["importedProfileID"] = importedID
            return try encodeJSON(object)
        }
        // The id the import landed on is not necessarily the one in the package: saying which one
        // it became is the difference between "your profile is here" and "a profile is here".
        return "Imported as \(importedID) (revision \(payload.revision))."
    }

    private static func renderExport(_ response: LocalAPIResponse, json: Bool) throws -> String {
        guard let package = response.package else {
            throw SavedViewCLI.SavedViewCLIRenderError.missingPayload("package")
        }
        if json { return try encodeJSON(["package": package]) }
        return package
    }

    /// A dry run and a write share the `changed` answer: "valid, nothing would change" is the
    /// fact a person confirming a preview needs before saying yes, and a write that changed
    /// nothing says so instead of claiming it applied something.
    private static func renderApply(
        _ response: LocalAPIResponse,
        profileID: String,
        expectedRevision: UInt64,
        dryRun: Bool,
        json: Bool
    ) throws -> String {
        let payload = try profilesPayload(response)
        guard let changed = response.changed else {
            throw SavedViewCLI.SavedViewCLIRenderError.missingPayload("changed")
        }
        if json {
            var object = try profilesJSONObject(payload)
            object["changed"] = changed
            object["dryRun"] = dryRun
            return try encodeJSON(object)
        }
        if dryRun {
            let verdict = changed ? "would change" : "already matches"
            return "Dry run: \(profileID) is valid, \(verdict) (revision \(payload.revision), expected \(expectedRevision)). Nothing written."
        }
        if changed {
            return "Applied \(profileID) (revision \(payload.revision))."
        }
        return "\(profileID) already matches the package (revision \(payload.revision)). Nothing written."
    }

    private static func renderList(_ response: LocalAPIResponse, json: Bool) throws -> String {
        let payload = try profilesPayload(response)
        if json {
            return try encodeProfilesJSON(payload)
        }
        var lines = [header(payload)]
        for profile in payload.profiles {
            let marker = profile.id == payload.activeProfileID ? "*" : " "
            lines.append(
                [
                    "\(marker) \(profile.id)",
                    profile.name,
                    profile.kind,
                    "\(profile.pinnedViewIDs.count) pinned",
                    profile.memberCount.map { "\($0) members" } ?? "members unknown",
                    "updated \(display(profile.updatedAt))"
                ].joined(separator: "  ")
            )
        }
        return lines.joined(separator: "\n")
    }

    private static func header(_ payload: LocalAPIProfilesPayload) -> String {
        let mode = payload.isReadOnly ? "read-only" : "read-write"
        return "revision \(payload.revision) · active \(payload.activeProfileID) · \(mode)"
    }

    private static func renderUse(
        _ response: LocalAPIResponse,
        profileID: String,
        expectedRevision: UInt64?,
        json: Bool
    ) throws -> String {
        let payload = try profilesPayload(response)
        if json {
            return try encodeProfilesJSON(payload)
        }
        // A `use` that changed nothing leaves the revision where it was; one that wrote a new
        // active profile moves it. Saying which happened is the difference between "your command
        // did something" and "your command was already true", and a success exit code cannot
        // carry that distinction on its own.
        if payload.revision == expectedRevision {
            return "\(profileID) is already active (revision \(payload.revision)). Nothing written."
        }
        return "Now using \(payload.activeProfileID) (revision \(payload.revision))."
    }

    private static func renderTeam(_ response: LocalAPIResponse, json: Bool) throws -> String {
        guard let team = response.team else {
            throw SavedViewCLI.SavedViewCLIRenderError.missingPayload("team summary")
        }
        if json {
            return try encodeJSON([
                "profileID": team.profileID,
                "revision": team.revision,
                "markdown": team.markdown
            ])
        }
        return team.markdown
    }

    private static func profilesPayload(_ response: LocalAPIResponse) throws
        -> LocalAPIProfilesPayload
    {
        guard let payload = response.profiles else {
            throw SavedViewCLI.SavedViewCLIRenderError.missingPayload("profiles")
        }
        return payload
    }

    /// A missing timestamp is `null` in JSON and `—` in text, never a fabricated date: an epoch
    /// placeholder is indistinguishable from a profile really created in 1970, and it would sort
    /// as the oldest (§5.5).
    private static func jsonTimestamp(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        return iso8601.string(from: date)
    }

    private static func display(_ date: Date?) -> String {
        guard let date else { return "—" }
        return iso8601.string(from: date)
    }

    private static func encodeProfilesJSON(_ payload: LocalAPIProfilesPayload) throws -> String {
        try encodeJSON(profilesJSONObject(payload))
    }

    private static func profilesJSONObject(_ payload: LocalAPIProfilesPayload) throws -> [String: Any] {
        [
            "revision": payload.revision,
            "isReadOnly": payload.isReadOnly,
            "activeProfileID": payload.activeProfileID,
            "profiles": payload.profiles.map { profile in
                [
                    "id": profile.id,
                    "name": profile.name,
                    "kind": profile.kind,
                    "pinnedViewIDs": profile.pinnedViewIDs,
                    "memberCount": profile.memberCount.map { $0 } ?? NSNull(),
                    "createdAt": jsonTimestamp(profile.createdAt),
                    "updatedAt": jsonTimestamp(profile.updatedAt)
                ] as [String: Any]
            }
        ]
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func encodeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        return String(decoding: data, as: UTF8.self)
    }

    static func exitCode(for error: Error) -> SavedViewCLIExitCode {
        switch error {
        case ProfileCLIError.help:
            return .success
        case ProfileCLIError.usage:
            return .usage
        case let renderError as SavedViewCLI.SavedViewCLIRenderError:
            switch renderError {
            case .failed(let code, _):
                switch code {
                case "unsupported_command", "data_unavailable", "profile_read_only":
                    return .unavailable
                case "invalid_request", "profile_not_found", "profile_invalid":
                    return .usage
                default:
                    return .protocolError
                }
            case .missingPayload:
                return .protocolError
            }
        default:
            return .protocolError
        }
    }

    /// Subcommand family names, so the executor routes without a second list to keep in sync.
    static let families: Set<String> = ["profile", "team"]

}

extension ProfileCLICommand {
    /// Whether this command writes through the store's compare-and-swap without the revision to do
    /// it with. The executor reads the file once and sends exactly one write; a create or edit must
    /// never be sent unguarded first and then again, because the first one can only be refused.
    var needsRevisionRead: Bool {
        switch self {
        case .create(_, _, _, _, _, _, _, let revision, _), .edit(_, _, _, _, _, let revision, _):
            return revision == nil
        default:
            return false
        }
    }

    /// The same command with the revision the executor just read. A command that already carries
    /// one is returned untouched: an explicit pin is the caller's answer, not a starting point.
    func pinning(_ revision: UInt64) -> ProfileCLICommand {
        switch self {
        case .create(
            let id, let name, let kind, let icon, let accent, let mode, let members, nil, let json
        ):
            return .create(
                id: id, name: name, kind: kind, icon: icon, accent: accent,
                notificationMode: mode, members: members, expectedRevision: revision, json: json
            )
        case .edit(let profileID, let name, let icon, let accent, let mode, nil, let json):
            return .edit(
                profileID: profileID, name: name, icon: icon, accent: accent,
                notificationMode: mode, expectedRevision: revision, json: json
            )
        default:
            return self
        }
    }
}

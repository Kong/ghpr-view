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
}

enum ProfileCLIError: Error, Equatable {
    case usage(String)

    var message: String {
        switch self {
        case .usage(let message): return message
        }
    }
}

enum ProfileCLI {

    static let usage = """
    ghpr profile list [--json]
    ghpr profile use <profile-id> [--revision N] [--json]
    ghpr team load [--json]
    ghpr team bottlenecks [--json]
    """

    /// `arguments` excludes the program name and the family word (`profile`, `team`).
    static func parse(family: String, arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        guard let subcommand = rest.first, !subcommand.hasPrefix("--") else {
            throw ProfileCLIError.usage("\(family) requires a subcommand.\n\n\(usage)")
        }
        rest.removeFirst()
        switch (family, subcommand) {
        case ("profile", "list"):
            return .list(json: try parseJSONFlag(rest, context: "profile list"))
        case ("profile", "use"):
            return try parseUse(rest)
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
            guard argument == "--json" else {
                throw ProfileCLIError.usage("Unknown option for \(context): \(argument)")
            }
            json = true
        }
        return json
    }

    private static func parseUse(_ arguments: [String]) throws -> ProfileCLICommand {
        var rest = arguments
        guard let profileID = rest.first, !profileID.hasPrefix("--") else {
            throw ProfileCLIError.usage("profile use requires a profile id.\n\n\(usage)")
        }
        rest.removeFirst()
        var revision: UInt64?
        var json = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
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

    // MARK: - Request mapping

    static func request(for command: ProfileCLICommand) -> LocalAPIRequest {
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
        }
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
        try encodeJSON([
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
        ])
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

import Foundation

/// A package the CLI was told to read but could not: a path typo or a closed stdin is the caller's
/// mistake, so it exits as usage rather than as a protocol failure.
struct GHPRCLIPackageReadError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

enum GHPRCLICommand: String, CaseIterable {
    case ping
    case status
    case prs
    case pr
    case snapshot
}

enum GHPRCLISection: String, CaseIterable, Codable {
    case authored
    case review
    case mentioned
    case directMentions = "direct-mentions"
    case merged
    case all
}

struct GHPRCLIOptions: Equatable {
    let command: GHPRCLICommand
    let json: Bool
    let socketPath: String
    let section: GHPRCLISection
    let limit: Int?
    let repository: String?
    let number: Int?
    /// `--profile`: read the snapshot surfaces as this profile instead of the active one. Only
    /// the commands §5.2 names carry it on the wire; the others have no profile semantics, and
    /// sending it anyway would imply the app could honour it.
    let profileID: String?
}

enum GHPRCLIParseError: LocalizedError, Equatable {
    case usage(String)

    var errorDescription: String? {
        switch self {
        case .usage(let message):
            return message
        }
    }
}

enum GHPRCLIExitCode: Int32 {
    case success = 0
    case usage = 1
    case unavailable = 2
    case protocolError = 3
}

struct GHPRPRsOutput: Codable, Equatable {
    let section: GHPRCLISection
    let pullRequests: [LocalPRSnapshot]
}

private struct GHPRContractExportOutput: Codable, Equatable {
    let skillVersion: String
    let presentationVersion: String
    let browserVersion: String
    let bridgeProtocol: String
    let targets: [SkillTarget]
    let permissions: [BrowserScope]
    let presentationSections: [PresentationSectionType]
    let browserSlots: [BrowserSlot]
    let agents: [SkillAgent]
    let safeDefaults: [String: String]
}

private struct GHPRSkillCommandOutput: Codable, Equatable {
    let operation: String
    let path: String
    let validation: SkillPackageValidation?
    let presentation: String?
    let browserContributions: String?
}

private struct GHPRExtensionArguments {
    var positionals: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []
}

enum GHPRCLI {
    static let usage = """
    Usage: ghpr [command] [options]

    Commands:
      ping        Check whether PRDashboard is running
      status      Show app health, auth, counts, and rate limit (default)
      prs         Show pull requests from the app snapshot
      pr          Show one pull request by repo and number
      snapshot    Print the current app snapshot
      contract    Inspect or export Extension Platform contracts
      skill       Scaffold, validate, test, preview, install, or pack a Skill
      profile     List, switch, create, edit, import, export or apply profiles
      team        Team Ops: review load and bottlenecks
    Options:
      --json                      Print JSON
      --socket PATH               Use a custom Unix socket path
      --section authored|review|mentioned|direct-mentions|merged|all
      --limit N                   Limit PR rows
      --repo OWNER/NAME           Repository for `pr` command
      --number N                  PR number for `pr` command
      --profile ID                Read as this profile (default: the active one)
      -h, --help                  Show this help
    """

    static func parse(
        arguments: [String],
        environment: [String: String]
    ) throws -> GHPRCLIOptions {
        var command: GHPRCLICommand?
        var json = false
        var socketPath: String?
        var section: GHPRCLISection = .all
        var limit: Int?
        var repository: String?
        var number: Int?
        var profileID: String?

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]

            if argument == "--json" {
                json = true
            } else if argument == "--socket" {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("--socket requires a path.")
                }
                socketPath = arguments[index]
            } else if argument.hasPrefix("--socket=") {
                socketPath = String(argument.dropFirst("--socket=".count))
            } else if argument == "--section" {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("--section requires a value.")
                }
                section = try parseSection(arguments[index])
            } else if argument.hasPrefix("--section=") {
                section = try parseSection(String(argument.dropFirst("--section=".count)))
            } else if argument == "--limit" {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("--limit requires a value.")
                }
                limit = try parseLimit(arguments[index])
            } else if argument.hasPrefix("--limit=") {
                limit = try parseLimit(String(argument.dropFirst("--limit=".count)))
            } else if argument == "--repo" {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("--repo requires a value.")
                }
                repository = arguments[index]
            } else if argument.hasPrefix("--repo=") {
                repository = String(argument.dropFirst("--repo=".count))
            } else if argument == "--profile" {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("--profile requires a profile id.")
                }
                profileID = arguments[index]
            } else if argument.hasPrefix("--profile=") {
                // The `=` form every other flag here accepts; `SavedViewCLI` takes it too, so a
                // person who writes it out of habit should not get a different answer depending on
                // which family the command belongs to.
                let value = String(argument.dropFirst("--profile=".count))
                guard !value.isEmpty else {
                    throw GHPRCLIParseError.usage("--profile requires a profile id.")
                }
                profileID = value
            } else if argument == "--number" {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("--number requires a value.")
                }
                number = try parseNumber(arguments[index])
            } else if argument.hasPrefix("--number=") {
                number = try parseNumber(String(argument.dropFirst("--number=".count)))
            } else if argument == "-h" || argument == "--help" {
                throw GHPRCLIParseError.usage(usage)
            } else if argument.hasPrefix("-") {
                throw GHPRCLIParseError.usage("Unknown option: \(argument)")
            } else if command == nil, let parsedCommand = GHPRCLICommand(rawValue: argument) {
                command = parsedCommand
            } else if command == nil {
                throw GHPRCLIParseError.usage("Unknown command: \(argument)")
            } else {
                throw GHPRCLIParseError.usage("Unexpected argument: \(argument)")
            }

            index += 1
        }

        return GHPRCLIOptions(
            command: command ?? .status,
            json: json,
            socketPath: socketPath ?? LocalSocketPath.resolvedPath(environment: environment),
            section: section,
            limit: limit,
            repository: repository,
            number: number,
            profileID: profileID
        )
    }

    static func run(
        arguments: [String],
        environment: [String: String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32 {
        if arguments.first == "contract" {
            return runContractCommand(
                arguments: Array(arguments.dropFirst()),
                stdout: stdout,
                stderr: stderr
            )
        }
        if arguments.first == "skill" {
            return runSkillCommand(
                arguments: Array(arguments.dropFirst()),
                stdout: stdout,
                stderr: stderr
            )
        }

        // The global socket option can precede a command, just as in the legacy CLI.
        if let first = arguments.first {
            let leadingSocket = first == "--socket" || first.hasPrefix("--socket=")
            let commandIndex = first == "--socket" ? 2 : (leadingSocket ? 1 : 0)
            if arguments.indices.contains(commandIndex), SavedViewCLI.subcommands.contains(arguments[commandIndex]) {
                let subcommand = arguments[commandIndex]
                var remaining = arguments
                remaining.remove(at: commandIndex)
                return runSavedViews(subcommand: subcommand, arguments: remaining, environment: environment,
                                     stdout: stdout, stderr: stderr)
            }
            if arguments.indices.contains(commandIndex), ProfileCLI.families.contains(arguments[commandIndex]) {
                let family = arguments[commandIndex]
                var remaining = arguments
                remaining.remove(at: commandIndex)
                return runProfiles(family: family, arguments: remaining, environment: environment,
                                   stdout: stdout, stderr: stderr)
            }
        }

        if arguments.contains("-h") || arguments.contains("--help") {
            stdout(usage)
            return GHPRCLIExitCode.success.rawValue
        }

        let options: GHPRCLIOptions
        do {
            options = try parse(arguments: arguments, environment: environment)
        } catch let error as GHPRCLIParseError {
            stderr("\(error.localizedDescription)\n\n\(usage)")
            return GHPRCLIExitCode.usage.rawValue
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.usage.rawValue
        }

        let request: LocalAPIRequest
        switch options.command {
        case .ping:
            request = LocalAPIRequest(command: .ping)
        case .pr:
            guard let repository = options.repository?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !repository.isEmpty,
                  let number = options.number else {
                stderr("`pr` requires --repo OWNER/NAME and --number N.\n\n\(usage)")
                return GHPRCLIExitCode.usage.rawValue
            }
            request = LocalAPIRequest(
                command: .pr,
                repository: repository,
                number: number,
                profileID: options.profileID
            )
        case .status, .prs, .snapshot:
            request = LocalAPIRequest(command: .snapshot, profileID: options.profileID)
        }

        let response: LocalAPIResponse
        do {
            response = try LocalSocketClient(socketPath: options.socketPath).send(request)
        } catch let error as LocalSocketClientError {
            // Both "the app is too old for this command" and "the app is not listening" are
            // unavailable (2); the hint is what tells a person which of the two it is.
            stderr("\(error.localizedDescription)\n\(SavedViewCLI.connectionHint(socketPath: options.socketPath))")
            switch error {
            case .unavailable:
                return GHPRCLIExitCode.unavailable.rawValue
            case .writeFailed, .readFailed, .emptyResponse, .invalidResponse:
                return GHPRCLIExitCode.protocolError.rawValue
            }
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }

        guard response.ok else {
            stderr(response.error?.message ?? "Local API request failed.")
            return GHPRCLIExitCode.protocolError.rawValue
        }

        do {
            switch options.command {
            case .ping:
                if options.json {
                    stdout(try renderJSON(response))
                } else {
                    stdout("PRDashboard is running.")
                }
            case .status:
                guard let snapshot = response.snapshot else {
                    stderr("Local API response did not include a snapshot.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                stdout(options.json ? try renderJSON(snapshot) : renderStatus(snapshot))
            case .prs:
                guard let snapshot = response.snapshot else {
                    stderr("Local API response did not include a snapshot.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                if options.json {
                    let output = GHPRPRsOutput(
                        section: options.section,
                        pullRequests: pullRequests(
                            in: snapshot,
                            section: options.section,
                            limit: options.limit
                        )
                    )
                    stdout(try renderJSON(output))
                } else {
                    stdout(
                        renderPRs(
                            snapshot,
                            section: options.section,
                            limit: options.limit
                        )
                    )
                }
            case .snapshot:
                guard let snapshot = response.snapshot else {
                    stderr("Local API response did not include a snapshot.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                stdout(options.json ? try renderJSON(snapshot) : renderStatus(snapshot))
            case .pr:
                guard let pullRequest = response.pullRequest else {
                    stderr("Local API response did not include a pull request.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                stdout(options.json ? try renderJSON(pullRequest) : renderPR(pullRequest))
            }
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }

        return GHPRCLIExitCode.success.rawValue
    }

    private static let contractUsage = """
    Usage:
      ghpr contract capabilities [--json]
      ghpr contract export [--version latest|v1] [--json]
      ghpr contract examples [--json]
    """

    private static let skillUsage = """
    Usage:
      ghpr skill scaffold --id ID --name NAME [--directory DIR] [--json]
      ghpr skill validate PATH [--json]
      ghpr skill test PATH [--json]
      ghpr skill preview PATH [--json]
      ghpr skill install PATH [--skills-root DIR] [--json]
      ghpr skill pack PATH [--output FILE] [--json]
    """

    /// Saved Views subcommands share the parse/render halves with the tests and only add the one
    /// thing a pure function cannot do: open the socket.
    private static func runSavedViews(
        subcommand: String,
        arguments: [String],
        environment: [String: String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32 {
        let command: SavedViewCLICommand
        let socketPath: String
        let profileID: String?
        do {
            let extracted = try SavedViewCLI.extractSocketOption(from: arguments)
            // `--profile` belongs to every scoped command (§5.2): pulling it out here keeps each
            // subcommand parser unchanged and still puts it on the wire.
            let scoped = try SavedViewCLI.extractProfileOption(from: extracted.arguments)
            command = try SavedViewCLI.parse(subcommand: subcommand, arguments: scoped.arguments)
            profileID = scoped.profileID
            socketPath = extracted.path ?? LocalSocketPath.resolvedPath(environment: environment)
        } catch let error as SavedViewCLIError {
            stderr(error.message)
            return SavedViewCLI.exitCode(for: error).rawValue
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.usage.rawValue
        }

        let response: LocalAPIResponse
        do {
            response = try LocalSocketClient(
                socketPath: socketPath
            ).send(SavedViewCLI.request(for: command, profileID: profileID))
        } catch let error as LocalSocketClientError {
            // Both "the app is too old for this command" and "the app is not listening" are
            // unavailable (2); the hint is what tells a person which of the two it is.
            stderr("\(error.localizedDescription)\n\(SavedViewCLI.connectionHint(socketPath: socketPath))")
            switch error {
            case .unavailable:
                return GHPRCLIExitCode.unavailable.rawValue
            case .writeFailed, .readFailed, .emptyResponse, .invalidResponse:
                return GHPRCLIExitCode.protocolError.rawValue
            }
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }

        do {
            stdout(try SavedViewCLI.render(response, for: command))
            return GHPRCLIExitCode.success.rawValue
        } catch let error as SavedViewCLI.SavedViewCLIRenderError {
            stderr(error.hint.map { "\(error.message)\n\($0)" } ?? error.message)
            return SavedViewCLI.exitCode(for: error).rawValue
        } catch {
            stderr((error as? SavedViewCLI.SavedViewCLIRenderError)?.message ?? error.localizedDescription)
            return SavedViewCLI.exitCode(for: error).rawValue
        }
    }

    /// Profiles and Team Ops. The extra step over `runSavedViews` is `profile_use`'s retry: a
    /// person typing `ghpr profile use work` cannot be expected to read a revision off a conflict
    /// and type it back, so the one retry §5.4 allows happens here, and only once — a second
    /// refusal is a real race and is reported as such.
    /// `-` reads the package from stdin, so `ghpr profile import -` pipes the way the rest of the
    /// tool suite does.
    private static func readPackage(path: String) throws -> String {
        if path == "-" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else {
                throw GHPRCLIPackageReadError(message: "stdin is not valid UTF-8.")
            }
            return text
        }
        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw GHPRCLIPackageReadError(
                message: "Could not read \(path): \(error.localizedDescription)"
            )
        }
    }

    private static func runProfiles(
        family: String,
        arguments: [String],
        environment: [String: String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32 {
        let command: ProfileCLICommand
        let socketPath: String
        do {
            let extracted = try SavedViewCLI.extractSocketOption(from: arguments)
            // Asking a family for help is a question about the CLI, not a request to the app:
            // it prints the usage, exits 0 and never opens the socket, whether or not PRDashboard
            // is running. An agent's first move is `ghpr profile --help`; failing that with a
            // usage error would look like the command family does not exist.
            if extracted.arguments.contains("-h") || extracted.arguments.contains("--help") {
                stdout(ProfileCLI.usage)
                return GHPRCLIExitCode.success.rawValue
            }
            command = try ProfileCLI.parse(family: family, arguments: extracted.arguments)
            socketPath = extracted.path ?? LocalSocketPath.resolvedPath(environment: environment)
        } catch let error as ProfileCLIError {
            stderr(error.message)
            return ProfileCLI.exitCode(for: error).rawValue
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.usage.rawValue
        }

        let client = LocalSocketClient(socketPath: socketPath)
        var response: LocalAPIResponse
        do {
            // `profile import` reads the package before it speaks: the socket carries text, and a
            // half-read file must fail here rather than as a request with no package.
            var packageText: String?
            if case .importPackage(let path, _, _) = command {
                packageText = try readPackage(path: path)
            }
            if case .apply(let path, _, _, _, _) = command {
                packageText = try readPackage(path: path)
            }
            // A create or edit without `--revision` asked to apply to what is current, so one read
            // supplies the revision and exactly one guarded write follows. Sending the unguarded
            // write first would be a request the service can only refuse — and a second request
            // for every plain `ghpr profile create`.
            var effective = command
            if command.needsRevisionRead {
                let listed = try client.send(LocalAPIRequest(command: .profilesList))
                guard listed.ok, let revision = listed.profiles?.revision else {
                    let refusal = listed.error
                    stderr(refusal?.message ?? "Could not read the profiles file.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                effective = command.pinning(revision)
            }
            // Unlike `use`, a conflict is *not* retried: the caller's draft was written against the
            // file they saw, and replaying it over a newer one would apply a stale name or accent
            // to somebody else's change.
            response = try client.send(
                ProfileCLI.request(for: effective, packageText: packageText)
            )
            // A switch is read-then-write, and both halves are the caller's (§5.4). The server
            // refuses a write with no revision, so an unpinned `use` asks the file what it holds
            // and sends that; one retry with the revision a conflict reported covers the window
            // between the two requests, and a second conflict is reported rather than looped.
            if case .use(let profileID, let pin, _) = command, pin == nil {
                let listed = try client.send(LocalAPIRequest(command: .profilesList))
                guard listed.ok, let revision = listed.profiles?.revision else {
                    let refusal = listed.error
                    stderr(refusal?.message ?? "Could not read the profiles file.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                response = try client.send(
                    LocalAPIRequest(
                        command: .profileUse,
                        profileID: profileID,
                        expectedRevision: revision
                    )
                )
                // Only the unpinned form retries. With `--revision N` the caller said "switch
                // only if it is still N", and a conflict is that answer: retrying with the
                // revision the conflict reported would turn an explicit pin into decoration.
                if let revision = ProfileCLI.retryRevision(for: response) {
                    response = try client.send(
                        LocalAPIRequest(
                            command: .profileUse,
                            profileID: profileID,
                            expectedRevision: revision
                        )
                    )
                }
            }
        } catch let error as GHPRCLIPackageReadError {
            stderr(error.message)
            return GHPRCLIExitCode.usage.rawValue
        } catch let error as LocalSocketClientError {
            stderr("\(error.localizedDescription)\n\(SavedViewCLI.connectionHint(socketPath: socketPath))")
            switch error {
            case .unavailable:
                return GHPRCLIExitCode.unavailable.rawValue
            case .writeFailed, .readFailed, .emptyResponse, .invalidResponse:
                return GHPRCLIExitCode.protocolError.rawValue
            }
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }

        guard response.ok else {
            let code = response.error?.code ?? ""
            let message = response.error?.message ?? "Local API request failed."
            let refusal = SavedViewCLI.SavedViewCLIRenderError.failed(code: code, message: message)
            stderr(refusal.hint.map { "\(message)\n\($0)" } ?? message)
            return ProfileCLI.exitCode(for: refusal).rawValue
        }

        do {
            // `--output` writes the package where the person asked for it and says so on the
            // terminal; without it the package text *is* the output, so a pipeline can redirect it.
            if case .export(_, let output, _) = command, let output, output != "-" {
                guard let package = response.package else {
                    stderr("The app returned no profile package.")
                    return GHPRCLIExitCode.protocolError.rawValue
                }
                do {
                    try package.write(toFile: output, atomically: true, encoding: .utf8)
                } catch {
                    stderr("Could not write \(output): \(error.localizedDescription)")
                    return GHPRCLIExitCode.usage.rawValue
                }
                stdout("Exported to \(output) (\(package.utf8.count) bytes).")
                return GHPRCLIExitCode.success.rawValue
            }
            stdout(try ProfileCLI.render(response, for: command))
            return GHPRCLIExitCode.success.rawValue
        } catch let error as SavedViewCLI.SavedViewCLIRenderError {
            stderr(error.hint.map { "\(error.message)\n\($0)" } ?? error.message)
            return ProfileCLI.exitCode(for: error).rawValue
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }
    }

    private static func runContractCommand(
        arguments: [String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32 {
        do {
            let parsed = try parseExtensionArguments(
                arguments,
                valueOptions: ["--version"]
            )
            if parsed.flags.contains("--help") {
                stdout(contractUsage)
                return GHPRCLIExitCode.success.rawValue
            }
            let operation = parsed.positionals.first ?? "capabilities"
            let json = parsed.flags.contains("--json")
            switch operation {
            case "capabilities":
                if json {
                    stdout(try renderExtensionJSON(ContractCapabilities.current))
                } else {
                    stdout([
                        "Skill contract: \(GHPRContract.skillVersion)",
                        "Presentation contract: \(GHPRContract.presentationVersion)",
                        "Browser contract: \(GHPRContract.browserVersion)",
                        "Browser slots: \(BrowserSlot.allCases.map(\.rawValue).joined(separator: ", "))",
                        "Agents: \(ContractCapabilities.current.supportedAgents.map(\.rawValue).joined(separator: ", "))"
                    ].joined(separator: "\n"))
                }
            case "export":
                let version = parsed.values["--version"] ?? "latest"
                guard version == "latest" || version == "v1" else {
                    throw GHPRCLIParseError.usage("Unsupported contract version: \(version)")
                }
                let export = GHPRContractExportOutput(
                    skillVersion: GHPRContract.skillVersion,
                    presentationVersion: GHPRContract.presentationVersion,
                    browserVersion: GHPRContract.browserVersion,
                    bridgeProtocol: GHPRContract.bridgeProtocol,
                    targets: SkillTarget.allCases,
                    permissions: BrowserScope.allCases,
                    presentationSections: PresentationSectionType.allCases,
                    browserSlots: BrowserSlot.allCases,
                    agents: ContractCapabilities.current.supportedAgents,
                    safeDefaults: [
                        "workspace.checkout": "none",
                        "workspace.cwd": "run_root",
                        "execution.isolation": "strict",
                        "workspace.access": "read_only",
                        "workspace.shell": "denied",
                        "network.access": "denied",
                        "automation.enabled": "false",
                        "tags.auto_apply": "false"
                    ]
                )
                stdout(try renderExtensionJSON(export))
            case "examples":
                let examples = [
                    "ghpr.skill.yaml": contractManifestExample,
                    "browser/contributions.yaml": contractBrowserExample
                ]
                if json {
                    stdout(try renderExtensionJSON(examples))
                } else {
                    stdout(
                        "# ghpr.skill.yaml\n\(contractManifestExample)\n\n" +
                            "# browser/contributions.yaml\n\(contractBrowserExample)"
                    )
                }
            default:
                throw GHPRCLIParseError.usage("Unknown contract command: \(operation)")
            }
            return GHPRCLIExitCode.success.rawValue
        } catch let error as GHPRCLIParseError {
            stderr("\(error.localizedDescription)\n\n\(contractUsage)")
            return GHPRCLIExitCode.usage.rawValue
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }
    }

    private static func runSkillCommand(
        arguments: [String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32 {
        do {
            let parsed = try parseExtensionArguments(
                arguments,
                valueOptions: ["--id", "--name", "--directory", "--output", "--skills-root"]
            )
            if parsed.flags.contains("--help") {
                stdout(skillUsage)
                return GHPRCLIExitCode.success.rawValue
            }
            guard let operation = parsed.positionals.first else {
                throw GHPRCLIParseError.usage("A Skill command is required.")
            }
            let json = parsed.flags.contains("--json")
            let currentDirectory = URL(
                fileURLWithPath: FileManager.default.currentDirectoryPath,
                isDirectory: true
            )
            let output: GHPRSkillCommandOutput
            switch operation {
            case "scaffold":
                guard let id = parsed.values["--id"],
                      let name = parsed.values["--name"] else {
                    throw GHPRCLIParseError.usage("scaffold requires --id and --name.")
                }
                let parent = URL(
                    fileURLWithPath: parsed.values["--directory"] ?? currentDirectory.path,
                    isDirectory: true
                )
                let packageURL = try SkillPackageManager.scaffold(
                    at: parent,
                    id: id,
                    displayName: name
                )
                output = GHPRSkillCommandOutput(
                    operation: operation,
                    path: packageURL.path,
                    validation: SkillPackageManager.validate(at: packageURL),
                    presentation: nil,
                    browserContributions: nil
                )
            case "validate", "test", "preview", "install", "pack":
                guard parsed.positionals.count == 2 else {
                    throw GHPRCLIParseError.usage("\(operation) requires one Skill package path.")
                }
                let packageURL = URL(
                    fileURLWithPath: parsed.positionals[1],
                    relativeTo: currentDirectory
                ).standardizedFileURL
                switch operation {
                case "validate":
                    output = GHPRSkillCommandOutput(
                        operation: operation,
                        path: packageURL.path,
                        validation: SkillPackageManager.validate(at: packageURL),
                        presentation: nil,
                        browserContributions: nil
                    )
                case "test":
                    output = GHPRSkillCommandOutput(
                        operation: operation,
                        path: packageURL.path,
                        validation: try SkillPackageManager.testFixture(at: packageURL),
                        presentation: nil,
                        browserContributions: nil
                    )
                case "preview":
                    let package = try SkillPackageManager.load(at: packageURL)
                    let validation = SkillPackageManager.validate(at: packageURL)
                    guard validation.valid else {
                        throw SkillPackageError.invalidManifest(validation.issues)
                    }
                    output = GHPRSkillCommandOutput(
                        operation: operation,
                        path: packageURL.path,
                        validation: validation,
                        presentation: try SkillPackageManager.readTextResource(
                            package.manifest.presentationPath,
                            under: package.rootURL
                        ),
                        browserContributions: try package.manifest.browserContributionsPath.map {
                            try SkillPackageManager.readTextResource(
                                $0,
                                under: package.rootURL
                            )
                        }
                    )
                case "install":
                    let skillsRootURL = parsed.values["--skills-root"].map {
                        URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
                    }
                    let installedURL = try SkillPackageManager.install(
                        packageURL: packageURL,
                        skillsRootURL: skillsRootURL ?? SkillPackageManager.defaultInstalledSkillsURL()
                    )
                    output = GHPRSkillCommandOutput(
                        operation: operation,
                        path: installedURL.path,
                        validation: SkillPackageManager.validate(at: installedURL),
                        presentation: nil,
                        browserContributions: nil
                    )
                case "pack":
                    let package = try SkillPackageManager.load(at: packageURL)
                    let destination = URL(
                        fileURLWithPath: parsed.values["--output"] ??
                            currentDirectory
                            .appendingPathComponent(
                                "\(package.manifest.id)-\(package.manifest.version).ghpr-skill.zip"
                            ).path
                    ).standardizedFileURL
                    let packedURL = try SkillPackageManager.pack(
                        packageURL: packageURL,
                        outputURL: destination
                    )
                    output = GHPRSkillCommandOutput(
                        operation: operation,
                        path: packedURL.path,
                        validation: SkillPackageManager.validate(at: packageURL),
                        presentation: nil,
                        browserContributions: nil
                    )
                default:
                    preconditionFailure("Validated Skill command was not handled.")
                }
            default:
                throw GHPRCLIParseError.usage("Unknown Skill command: \(operation)")
            }
            if json {
                stdout(try renderExtensionJSON(output))
            } else {
                var lines = ["\(output.operation.capitalized): \(output.path)"]
                if let validation = output.validation {
                    lines.append(validation.valid ? "Contract: valid" : "Contract: invalid")
                    lines.append(contentsOf: validation.issues.map {
                        "[\($0.severity.rawValue)] \($0.path): \($0.message)"
                    })
                }
                if let presentation = output.presentation {
                    lines.append("\nPresentation\n\(presentation)")
                }
                if let browser = output.browserContributions {
                    lines.append("\nBrowser contributions\n\(browser)")
                }
                stdout(lines.joined(separator: "\n"))
            }
            return output.validation?.valid == false
                ? GHPRCLIExitCode.protocolError.rawValue
                : GHPRCLIExitCode.success.rawValue
        } catch let error as GHPRCLIParseError {
            stderr("\(error.localizedDescription)\n\n\(skillUsage)")
            return GHPRCLIExitCode.usage.rawValue
        } catch {
            stderr(error.localizedDescription)
            return GHPRCLIExitCode.protocolError.rawValue
        }
    }

    private static func parseExtensionArguments(
        _ arguments: [String],
        valueOptions: Set<String>
    ) throws -> GHPRExtensionArguments {
        var parsed = GHPRExtensionArguments()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--json" || argument == "--help" || argument == "-h" {
                parsed.flags.insert(argument == "-h" ? "--help" : argument)
            } else if valueOptions.contains(argument) {
                index += 1
                guard index < arguments.count else {
                    throw GHPRCLIParseError.usage("\(argument) requires a value.")
                }
                parsed.values[argument] = arguments[index]
            } else if let separator = argument.firstIndex(of: "=") {
                let name = String(argument[..<separator])
                guard valueOptions.contains(name) else {
                    throw GHPRCLIParseError.usage("Unknown option: \(name)")
                }
                parsed.values[name] = String(argument[argument.index(after: separator)...])
            } else if argument.hasPrefix("-") {
                throw GHPRCLIParseError.usage("Unknown option: \(argument)")
            } else {
                parsed.positionals.append(argument)
            }
            index += 1
        }
        return parsed
    }

    private static let contractManifestExample = """
    api_version: ghpr.dev/skill/v1
    id: example.ci.check
    version: 1.0.0
    display_name: Example CI Check
    targets:
      - pull_request
      - failed_workflow_run
    execution:
      agents:
        - omp
        - claude_code
      default_agent: omp
      isolation: strict
    workspace:
      checkout: none
      cwd: run_root
      access: read_only
      shell: denied
    network:
      access: denied
    result:
      schema: schemas/result.schema.json
    presentation:
      file: presentation/presentation.yaml
    automation:
      enabled: false
    tags:
      auto_apply: false
    """

    private static let contractBrowserExample = """
    api_version: ghpr.dev/browser/v1
    surfaces:
      - github.pull_request
    contributions:
      - id: example-action
        slot: pr.header.actions
        component:
          type: action
          label: Run Example CI Check
          tone: analysis
        action:
          kind: run_skill
          skill_id: example.ci.check
    """

    static func renderStatus(_ snapshot: LocalSnapshot) -> String {
        let authDescription: String
        if snapshot.auth.isAuthenticated {
            let username = snapshot.auth.username ?? "unknown"
            if let method = snapshot.auth.method {
                authDescription = "\(username) (\(method))"
            } else {
                authDescription = username
            }
        } else {
            authDescription = "not authenticated"
        }

        var refreshDescription = "\(snapshot.refresh.status), updated \(formatDate(snapshot.refresh.lastUpdated))"
        if snapshot.refresh.isLoading {
            refreshDescription += ", loading"
        }
        if let error = snapshot.refresh.error {
            refreshDescription += ", error: \(error)"
        }

        return [
            "PRDashboard: running",
            "Version: \(snapshot.app.version) (\(snapshot.app.build))",
            "Auth: \(authDescription)",
            "Refresh: \(refreshDescription)",
            "Counts: authored \(snapshot.summary.authored), review \(snapshot.summary.reviewRequests), mentioned \(snapshot.summary.mentioned), direct-mentions \(snapshot.summary.directMentions), merged-last-24h \(snapshot.summary.mergedLast24h)",
            "Unresolved: authored \(snapshot.summary.authoredUnresolved), total \(snapshot.summary.totalUnresolved)",
            "CI: ready \(snapshot.summary.readyToMerge), changes-requested \(snapshot.summary.changesRequested), failing \(snapshot.summary.ciFailing), running \(snapshot.summary.ciRunning), waiting-review \(snapshot.summary.waitingForMyReview)",
            "Rate limit: \(snapshot.rateLimit.remaining)/\(snapshot.rateLimit.limit) remaining, resets \(formatDate(snapshot.rateLimit.resetAt))"
        ].joined(separator: "\n")
    }

    static func renderPRs(
        _ snapshot: LocalSnapshot,
        section: GHPRCLISection,
        limit: Int?
    ) -> String {
        let prs = pullRequests(in: snapshot, section: section, limit: limit)
        guard !prs.isEmpty else {
            return "No pull requests."
        }

        let headers = ["Section", "Repo", "PR", "CI", "Unres", "Review", "Title", "URL"]
        let rows = prs.map { pr in
            [
                pr.section.rawValue,
                pr.repository,
                "#\(pr.number)",
                ciDescription(for: pr),
                "\(pr.unresolvedCount)",
                pr.myReviewStatus ?? "-",
                pr.title,
                pr.url
            ]
        }

        return renderTable(headers: headers, rows: rows)
    }

    static func pullRequests(
        in snapshot: LocalSnapshot,
        section: GHPRCLISection,
        limit: Int?
    ) -> [LocalPRSnapshot] {
        let selected: [LocalPRSnapshot]
        switch section {
        case .authored:
            selected = snapshot.pullRequests.authored
        case .review:
            selected = snapshot.pullRequests.reviewRequests
        case .mentioned:
            selected = snapshot.pullRequests.mentioned
        case .directMentions:
            selected = snapshot.pullRequests.directMentions
        case .merged:
            selected = snapshot.pullRequests.mergedLast24h
        case .all:
            selected = snapshot.pullRequests.authored +
                snapshot.pullRequests.reviewRequests +
                snapshot.pullRequests.mentioned +
                snapshot.pullRequests.directMentions +
                snapshot.pullRequests.mergedLast24h
        }

        if let limit {
            return Array(selected.prefix(limit))
        }
        return selected
    }

    static func renderPR(_ pr: LocalPRSnapshot) -> String {
        var lines: [String] = [
            "Repository: \(pr.repository)",
            "Number: #\(pr.number)",
            "Title: \(pr.title)",
            "Author: \(pr.author)",
            "URL: \(pr.url)",
            "Section: \(pr.section.rawValue)",
            "State: \(pr.state)\(pr.isDraft ? " (draft)" : "")",
            "Updated: \(formatDate(pr.updatedAt))"
        ]
        if let mergedAt = pr.mergedAt {
            lines.append("Merged: \(formatDate(mergedAt))")
        }
        lines.append("CI: \(ciDescription(for: pr))")
        let ignoredFailureCount = pr.ciStatus == "SUCCESS" ? pr.checkFailureCount : 0
        let effectiveFailureCount = pr.checkFailureCount - ignoredFailureCount
        let ignoredSuffix = ignoredFailureCount > 0 ? ", ignored \(ignoredFailureCount)" : ""
        lines.append(
            "Checks: success \(pr.checkSuccessCount), failure \(effectiveFailureCount), pending \(pr.checkPendingCount)\(ignoredSuffix)"
        )
        lines.append("Unresolved: \(pr.unresolvedCount)")
        lines.append("Approvals: \(pr.approvalCount)")
        if let changesRequested = pr.changesRequestedCount {
            lines.append("Changes requested: \(changesRequested)")
        }
        if let myReview = pr.myReviewStatus {
            lines.append("My review: \(myReview)")
        }
        if pr.hasBaseConflicts {
            lines.append("Base conflicts: yes")
        }
        if pr.isPinned {
            lines.append("Pinned: yes")
        }
        if let jira = pr.jiraTicket {
            lines.append("Jira: \(jira)")
        }
        return lines.joined(separator: "\n")
    }

    static func renderJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try LocalAPIJSON.encode(value, prettyPrinted: true)
        return String(decoding: data, as: UTF8.self)
    }

    private static func renderExtensionJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func parseSection(_ value: String) throws -> GHPRCLISection {
        guard let section = GHPRCLISection(rawValue: value) else {
            throw GHPRCLIParseError.usage("Unknown section: \(value)")
        }
        return section
    }

    private static func parseLimit(_ value: String) throws -> Int {
        guard let limit = Int(value), limit > 0 else {
            throw GHPRCLIParseError.usage("--limit requires a positive integer.")
        }
        return limit
    }

    private static func parseNumber(_ value: String) throws -> Int {
        guard let number = Int(value), number > 0 else {
            throw GHPRCLIParseError.usage("--number requires a positive integer.")
        }
        return number
    }

    private static func ciDescription(for pr: LocalPRSnapshot) -> String {
        if pr.ciIsRunning {
            return pr.ciStatus.map { "\($0)/running" } ?? "RUNNING"
        }
        return pr.ciStatus ?? "-"
    }

    private static func renderTable(headers: [String], rows: [[String]]) -> String {
        let caps = [10, 32, 8, 16, 7, 16, 60, 80]
        let widths = headers.indices.map { index in
            let rowWidth = rows.map { $0[index].count }.max() ?? 0
            return min(max(headers[index].count, rowWidth), caps[index])
        }

        let header = renderRow(headers, widths: widths)
        let separator = widths.map { String(repeating: "-", count: $0) }.joined(separator: "-+-")
        let body = rows.map { renderRow($0, widths: widths) }
        return ([header, separator] + body).joined(separator: "\n")
    }

    private static func renderRow(_ values: [String], widths: [Int]) -> String {
        values.enumerated().map { index, value in
            pad(truncate(value, width: widths[index]), to: widths[index])
        }.joined(separator: " | ")
    }

    private static func truncate(_ value: String, width: Int) -> String {
        guard value.count > width else { return value }
        guard width > 3 else { return String(value.prefix(width)) }
        return "\(value.prefix(width - 3))..."
    }

    private static func pad(_ value: String, to width: Int) -> String {
        guard value.count < width else { return value }
        return value + String(repeating: " ", count: width - value.count)
    }

    private static let iso8601Formatter = ISO8601DateFormatter()

    private static func formatDate(_ date: Date) -> String {
        iso8601Formatter.string(from: date)
    }
}

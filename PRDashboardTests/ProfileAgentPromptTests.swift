import XCTest
@testable import PRDashboard

final class ProfileAgentPromptTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profile-agent-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private func makeExecutable(_ url: URL, script: String = "#!/bin/bash\nexit 0\n") throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func context(from prompt: String) throws -> [String: Any] {
        let marker = "```json"
        let start = try XCTUnwrap(prompt.range(of: marker))
        let remainder = prompt[start.upperBound...]
        let end = try XCTUnwrap(remainder.range(of: "```"))
        let block = String(remainder[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(block.utf8)) as? [String: Any]
        )
    }

    private let sampleProfiles = [
        Profile(id: "personal-default", name: "Personal Daily", kind: .personal),
        Profile(id: "team-sampleorg", name: "Team", kind: .team)
    ]

    private func runBash(token: String, argument: String, home: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "\(token) \(argument)"]
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Prompt rendering

    func testPromptInjectsResolvedCLIAndProfileContextAsJSON() throws {
        let prompt = ProfileAgentPrompt.make(
            profiles: sampleProfiles,
            activeProfileID: "team-sampleorg",
            cli: .executable("/opt/homebrew/bin/ghpr"),
            loginHomeDirectory: "/Users/alice"
        )
        let json = try context(from: prompt)

        XCTAssertEqual(json["cliCommand"] as? String, "'/opt/homebrew/bin/ghpr'")
        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default", "team-sampleorg"])
        let active = try XCTUnwrap(json["activeProfile"] as? [String: String])
        XCTAssertEqual(active["id"], "team-sampleorg")
        XCTAssertEqual(active["type"], "team")
        XCTAssertFalse(prompt.contains(NSHomeDirectory()))
        XCTAssertFalse(prompt.contains("/Users/"))
        XCTAssertFalse(prompt.contains("ghp_"))
        XCTAssertFalse(prompt.contains("PATH="))
    }

    func testPromptUsesHomeRelativeQuotedInvocationAndNeverLeaksTheAccountName() throws {
        let loginHome = "/Users/alice"
        let executable = "/Users/alice/Library/Application Support/ghpr/preview-tools/df8d360a/bin/ghpr"
        let token = #""$HOME"'/Library/Application Support/ghpr/preview-tools/df8d360a/bin/ghpr'"#
        let prompt = ProfileAgentPrompt.make(
            profiles: sampleProfiles,
            activeProfileID: "personal-default",
            cli: .executable(executable),
            loginHomeDirectory: loginHome
        )
        let json = try context(from: prompt)

        XCTAssertEqual(json["cliCommand"] as? String, token)
        XCTAssertTrue(prompt.contains("Run `\(token) profile list --json`"))
        XCTAssertTrue(prompt.contains("`\(token) profile --help`"))
        XCTAssertTrue(prompt.contains("`\(token) profile export <id>`"))
        XCTAssertTrue(prompt.contains("`\(token) profile apply <path|-> --id <profile-id> --revision N --dry-run`"))
        XCTAssertTrue(prompt.contains("`\(token) profile import <path|-> --revision N`"))
        XCTAssertFalse(prompt.contains("/Users/alice"))
        XCTAssertFalse(prompt.contains(NSHomeDirectory()))
        XCTAssertFalse(prompt.lowercased().contains("mcp-ghpr"))
    }

    func testPromptUsesLoginHomeNotTheSandboxFixtureHome() throws {
        let fakeHome = directory.appendingPathComponent("login-home", isDirectory: true)
        let sandboxHome = directory.appendingPathComponent("fixture-home", isDirectory: true)
        let executable = fakeHome
            .appendingPathComponent("Library/Application Support/ghpr/preview-tools/df8d360a/bin/ghpr")
        try makeExecutable(executable)

        let resolution = ProfileAgentCLILocator.resolve(
            environment: [
                "HOME": sandboxHome.path,
                "CFFIXED_USER_HOME": sandboxHome.path,
                ProfileAgentCLILocator.previewLauncherEnvironmentKey: executable.path
            ],
            bundleURL: directory.appendingPathComponent("Preview.app"),
            bundleIdentifier: "com.xiaocang.PRDashboard.profiles-layout",
            loginHomeDirectory: fakeHome.path
        )
        XCTAssertEqual(resolution, .executable(executable.path))
        let prompt = ProfileAgentPrompt.make(
            profiles: sampleProfiles,
            activeProfileID: "personal-default",
            cli: resolution,
            loginHomeDirectory: fakeHome.path
        )
        XCTAssertTrue(prompt.contains(#""$HOME"'/Library/Application Support/ghpr/preview-tools/df8d360a/bin/ghpr'"#))
        XCTAssertFalse(prompt.contains(sandboxHome.path))
        XCTAssertFalse(prompt.contains(fakeHome.path))
    }

    func testPromptOmitsSuspiciousProfileIDsAndNeverLeaksPaths() throws {
        let suspicious = "/Users/alice/secret?token=abc123"
        let profiles = [
            Profile(id: "personal-default", name: "Personal Daily", kind: .personal),
            Profile(id: suspicious, name: "Bad", kind: .personal),
            Profile(id: "bad id with spaces", name: "Bad2", kind: .personal)
        ]
        let prompt = ProfileAgentPrompt.make(
            profiles: profiles,
            activeProfileID: suspicious,
            cli: .executable("/opt/homebrew/bin/ghpr"),
            loginHomeDirectory: "/Users/alice"
        )
        let json = try context(from: prompt)

        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default"])
        XCTAssertTrue(json["activeProfile"] is NSNull)
        XCTAssertFalse(prompt.contains(suspicious))
        XCTAssertFalse(prompt.contains("abc123"))
        XCTAssertFalse(prompt.contains("bad id with spaces"))
        XCTAssertFalse(prompt.contains("/Users/"))
    }

    func testPromptCarriesTheCLIWorkflowAndGuardrails() throws {
        let token = "'/opt/homebrew/bin/ghpr'"
        let prompt = ProfileAgentPrompt.make(
            profiles: [Profile(id: "personal-default", name: "Personal Daily", kind: .personal)],
            activeProfileID: "personal-default",
            cli: .executable("/opt/homebrew/bin/ghpr"),
            loginHomeDirectory: "/Users/alice"
        )
        for phrase in [
            "Do not use MCP tools",
            "\(token) profile list --json",
            "\(token) profile --help",
            "\(token) profile export <id>",
            "\(token) profile apply <path|-> --id <profile-id> --revision N --dry-run",
            "\(token) profile import <path|-> --revision N",
            "check whether it lists the `profile apply` subcommand",
            "ghpr profile apply <path|-> --id <profile-id> --revision N [--dry-run] [--json]",
            "--dry-run",
            "--revision",
            "exact decimal integer",
            "notifications.mode = \"off\"",
            "strictly read-only",
            "explicit confirmation"
        ] {
            XCTAssertTrue(prompt.contains(phrase), "missing workflow guardrail: \(phrase)")
        }
        XCTAssertFalse(prompt.lowercased().contains("mcp-ghpr"))
        XCTAssertFalse(prompt.contains("sampleorg"))
    }

    func testPromptFallsBackWhenActiveProfileIsMissing() throws {
        let prompt = ProfileAgentPrompt.make(
            profiles: [Profile(id: "personal-default", name: "Personal Daily", kind: .personal)],
            activeProfileID: "missing",
            cli: .executable("/opt/homebrew/bin/ghpr")
        )
        let json = try context(from: prompt)
        XCTAssertTrue(json["activeProfile"] is NSNull)
        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default"])
    }

    // MARK: - Missing CLI prompts

    func testMissingInstallationPromptAsksForInstallOrFullPath() throws {
        let prompt = ProfileAgentPrompt.make(
            profiles: sampleProfiles,
            activeProfileID: "personal-default",
            cli: .notInstalled,
            loginHomeDirectory: "/Users/alice"
        )
        let json = try context(from: prompt)
        XCTAssertTrue(json["cliCommand"] is NSNull)
        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default", "team-sampleorg"])
        XCTAssertTrue(prompt.contains("Install the `ghpr` CLI, then copy this prompt again"))
        XCTAssertTrue(prompt.contains("Provide the full path to an existing executable `ghpr`"))
        XCTAssertTrue(prompt.contains("test -x"))
        XCTAssertTrue(prompt.contains("Simply copying the prompt again after the user supplies a path will not let a Finder-launched app find it"))
        XCTAssertFalse(prompt.contains("/opt/homebrew"))
        XCTAssertFalse(prompt.contains("/usr/local/bin"))
        XCTAssertFalse(prompt.contains("/Users/alice"))
    }

    func testMissingPreviewLauncherPromptNeverFallsBack() throws {
        let prompt = ProfileAgentPrompt.make(
            profiles: sampleProfiles,
            activeProfileID: "personal-default",
            cli: .previewLauncherMissing,
            loginHomeDirectory: "/Users/alice"
        )
        let json = try context(from: prompt)
        XCTAssertTrue(json["cliCommand"] is NSNull)
        XCTAssertTrue(prompt.contains("preview launcher is unavailable"))
        XCTAssertTrue(prompt.contains("Do not fall back to another `ghpr` installation, socket, or PATH lookup"))
        XCTAssertFalse(prompt.contains("profile list --json"))
        XCTAssertFalse(prompt.contains("/Users/alice"))
    }

    // MARK: - Locator

    func testPreviewLauncherEnvironmentWinsAndValidatesExecutable() throws {
        let launcher = directory.appendingPathComponent("preview tools/bin/gh pr")
        try makeExecutable(launcher)
        let resolution = ProfileAgentCLILocator.resolve(
            environment: [ProfileAgentCLILocator.previewLauncherEnvironmentKey: launcher.path],
            bundleURL: directory.appendingPathComponent("PRDashboard.app"),
            bundleIdentifier: ProfileAgentCLILocator.productionBundleIdentifier,
            loginHomeDirectory: directory.path,
            stableInstallPaths: []
        )
        XCTAssertEqual(resolution, .executable(launcher.path))
    }

    func testPreviewMissingOrInvalidLauncherNeverFallsBackToProductionCandidates() throws {
        let bundle = directory.appendingPathComponent("Preview.app", isDirectory: true)
        let builtin = bundle.appendingPathComponent("Contents/Resources/ghpr")
        try makeExecutable(builtin)
        let stable = directory.appendingPathComponent("stable/ghpr")
        try makeExecutable(stable)
        let pathBin = directory.appendingPathComponent("bin", isDirectory: true)
        try makeExecutable(pathBin.appendingPathComponent("ghpr"))

        for environment in [
            [String: String](),
            [ProfileAgentCLILocator.previewLauncherEnvironmentKey: ""],
            [ProfileAgentCLILocator.previewLauncherEnvironmentKey: "/does/not/exist/ghpr"],
            [ProfileAgentCLILocator.previewLauncherEnvironmentKey: "relative/ghpr"],
            [ProfileAgentCLILocator.previewLauncherEnvironmentKey: directory.path],
            [ProfileAgentCLILocator.previewLauncherEnvironmentKey: builtin.path, "PATH": pathBin.path]
        ] {
            let resolution = ProfileAgentCLILocator.resolve(
                environment: environment,
                bundleURL: bundle,
                bundleIdentifier: "com.xiaocang.PRDashboard.profiles-layout",
                loginHomeDirectory: directory.path,
                stableInstallPaths: [stable.path]
            )
            if environment[ProfileAgentCLILocator.previewLauncherEnvironmentKey] == builtin.path {
                XCTAssertEqual(resolution, .executable(builtin.path))
            } else {
                XCTAssertEqual(resolution, .previewLauncherMissing,
                    "preview must not fall back for environment: \(environment)")
            }
        }
    }

    func testPreviewIdentityWithoutEnvironmentDoesNotUseProductionCLI() throws {
        let bundle = directory.appendingPathComponent("Preview.app", isDirectory: true)
        let builtin = bundle.appendingPathComponent("Contents/Resources/ghpr")
        try makeExecutable(builtin)
        let resolution = ProfileAgentCLILocator.resolve(
            environment: ["PATH": directory.path],
            bundleURL: bundle,
            bundleIdentifier: "com.xiaocang.PRDashboard.joint-preview",
            loginHomeDirectory: directory.path,
            stableInstallPaths: []
        )
        XCTAssertEqual(resolution, .previewLauncherMissing)
    }

    func testProductionChecksBuiltInThenStableDirectoriesThenPath() throws {
        let bundle = directory.appendingPathComponent("PRDashboard.app", isDirectory: true)
        let builtin = bundle.appendingPathComponent("Contents/Resources/ghpr")
        try makeExecutable(builtin)
        let stable = directory.appendingPathComponent("stable/bin/ghpr")
        try makeExecutable(stable)
        let pathBin = directory.appendingPathComponent("pathbin", isDirectory: true)
        try makeExecutable(pathBin.appendingPathComponent("ghpr"))

        let builtInResolution = ProfileAgentCLILocator.resolve(
            environment: ["PATH": pathBin.path],
            bundleURL: bundle,
            bundleIdentifier: ProfileAgentCLILocator.productionBundleIdentifier,
            loginHomeDirectory: directory.path,
            stableInstallPaths: [stable.path]
        )
        XCTAssertEqual(builtInResolution, .executable(builtin.path))

        let stableResolution = ProfileAgentCLILocator.resolve(
            environment: ["PATH": pathBin.path],
            bundleURL: directory.appendingPathComponent("Empty.app", isDirectory: true),
            bundleIdentifier: ProfileAgentCLILocator.productionBundleIdentifier,
            loginHomeDirectory: directory.path,
            stableInstallPaths: [stable.path]
        )
        XCTAssertEqual(stableResolution, .executable(stable.path))

        let pathResolution = ProfileAgentCLILocator.resolve(
            environment: ["PATH": "/usr/bin:\(pathBin.path)"],
            bundleURL: directory.appendingPathComponent("Empty.app", isDirectory: true),
            bundleIdentifier: ProfileAgentCLILocator.productionBundleIdentifier,
            loginHomeDirectory: directory.path,
            stableInstallPaths: []
        )
        XCTAssertEqual(pathResolution, .executable(pathBin.appendingPathComponent("ghpr").path))
    }

    func testProductionReportsNotInstalledWhenNoCandidateIsExecutable() throws {
        let nonExecutable = directory.appendingPathComponent("bin/ghpr")
        try FileManager.default.createDirectory(
            at: nonExecutable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/bash\n".utf8).write(to: nonExecutable)
        let directoryCandidate = directory.appendingPathComponent("dirbin/ghpr", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryCandidate, withIntermediateDirectories: true)

        let resolution = ProfileAgentCLILocator.resolve(
            environment: ["PATH": nonExecutable.deletingLastPathComponent().path],
            bundleURL: directory.appendingPathComponent("Empty.app", isDirectory: true),
            bundleIdentifier: ProfileAgentCLILocator.productionBundleIdentifier,
            loginHomeDirectory: directory.path,
            stableInstallPaths: [nonExecutable.path, directoryCandidate.path]
        )
        XCTAssertEqual(resolution, .notInstalled)
    }

    func testResolverRejectsBackticksAndControlCharactersInCandidatePaths() throws {
        let backtickExecutable = directory.appendingPathComponent("gh`pr/ghpr")
        try makeExecutable(backtickExecutable)
        XCTAssertFalse(ProfileAgentCLILocator.isExecutableFile(backtickExecutable.path))
        let newlineExecutable = directory.appendingPathComponent("bad\nbin/ghpr")
        try makeExecutable(newlineExecutable)
        XCTAssertFalse(ProfileAgentCLILocator.isExecutableFile(newlineExecutable.path))

        for unsafe in [backtickExecutable, newlineExecutable] {
            let previewResolution = ProfileAgentCLILocator.resolve(
                environment: [ProfileAgentCLILocator.previewLauncherEnvironmentKey: unsafe.path],
                bundleURL: directory.appendingPathComponent("Preview.app"),
                bundleIdentifier: "com.xiaocang.PRDashboard.profiles-layout",
                loginHomeDirectory: directory.path,
                stableInstallPaths: []
            )
            XCTAssertEqual(previewResolution, .previewLauncherMissing)

            let productionResolution = ProfileAgentCLILocator.resolve(
                environment: ["PATH": unsafe.deletingLastPathComponent().path],
                bundleURL: directory.appendingPathComponent("Empty.app"),
                bundleIdentifier: ProfileAgentCLILocator.productionBundleIdentifier,
                loginHomeDirectory: directory.path,
                stableInstallPaths: [unsafe.path]
            )
            XCTAssertEqual(productionResolution, .notInstalled)
        }

        let safeExecutable = directory.appendingPathComponent("ordinary space/gh'pr")
        try makeExecutable(safeExecutable)
        let safeResolution = ProfileAgentCLILocator.resolve(
            environment: [ProfileAgentCLILocator.previewLauncherEnvironmentKey: safeExecutable.path],
            bundleURL: directory.appendingPathComponent("Preview.app"),
            bundleIdentifier: "com.xiaocang.PRDashboard.profiles-layout",
            loginHomeDirectory: directory.path,
            stableInstallPaths: []
        )
        XCTAssertEqual(safeResolution, .executable(safeExecutable.path))
    }

    func testCommandTokenQuotesSpacesSingleQuotesAndHomeSafelyUnderBash() throws {
        let loginHome = directory.appendingPathComponent("alice home", isDirectory: true)
        let homeExecutable = loginHome
            .appendingPathComponent("Library/Application Support/gh'pr dir/gh pr")
        try makeExecutable(homeExecutable, script: "#!/bin/bash\nprintf '%s' \"$1\"\n")
        let homeToken = ProfileAgentCLILocator.commandToken(
            for: homeExecutable.path,
            loginHomeDirectory: loginHome.path
        )
        XCTAssertEqual(homeToken, #""$HOME"'/Library/Application Support/gh'\''pr dir/gh pr'"#)
        XCTAssertFalse(homeToken.contains(loginHome.path))
        XCTAssertEqual(try runBash(token: homeToken, argument: "home-ok", home: loginHome.path), "home-ok")

        let externalExecutable = directory.appendingPathComponent("outside ' bin/gh pr")
        try makeExecutable(externalExecutable, script: "#!/bin/bash\nprintf '%s' \"$1\"\n")
        let externalToken = ProfileAgentCLILocator.commandToken(
            for: externalExecutable.path,
            loginHomeDirectory: loginHome.path
        )
        XCTAssertTrue(externalToken.hasPrefix("'") && externalToken.hasSuffix("'"))
        XCTAssertFalse(externalToken.contains(loginHome.path))
        XCTAssertEqual(try runBash(token: externalToken, argument: "outside-ok", home: loginHome.path), "outside-ok")
    }
}

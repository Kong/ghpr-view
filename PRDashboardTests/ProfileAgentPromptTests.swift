import XCTest
@testable import PRDashboard

final class ProfileAgentPromptTests: XCTestCase {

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

    func testPromptInjectsSafeProfileContextAsJSON() throws {
        let profiles = [
            Profile(id: "personal-default", name: "Personal Daily", kind: .personal),
            Profile(id: "team-kong", name: "Team", kind: .team)
        ]
        let prompt = ProfileAgentPrompt.make(profiles: profiles, activeProfileID: "team-kong")
        let json = try context(from: prompt)

        XCTAssertEqual(json["cliCommand"] as? String, "ghpr")
        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default", "team-kong"])
        let active = try XCTUnwrap(json["activeProfile"] as? [String: String])
        XCTAssertEqual(active["id"], "team-kong")
        XCTAssertEqual(active["type"], "team")
        XCTAssertFalse(prompt.contains(NSHomeDirectory()))
        XCTAssertFalse(prompt.contains("/Users/"))
        XCTAssertFalse(prompt.contains("ghp_"))
        XCTAssertFalse(prompt.contains("PATH="))
    }

    func testPromptOmitsSuspiciousProfileIDsAndNeverLeaksPaths() throws {
        let suspicious = "/Users/alice/secret?token=abc123"
        let profiles = [
            Profile(id: "personal-default", name: "Personal Daily", kind: .personal),
            Profile(id: suspicious, name: "Bad", kind: .personal),
            Profile(id: "bad id with spaces", name: "Bad2", kind: .personal)
        ]
        let prompt = ProfileAgentPrompt.make(profiles: profiles, activeProfileID: suspicious)
        let json = try context(from: prompt)

        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default"])
        XCTAssertTrue(json["activeProfile"] is NSNull)
        XCTAssertFalse(prompt.contains(suspicious))
        XCTAssertFalse(prompt.contains("abc123"))
        XCTAssertFalse(prompt.contains("bad id with spaces"))
        XCTAssertFalse(prompt.contains("personal-default") && prompt.contains("/Users/"))
    }

    func testPromptCarriesTheCLIWorkflowAndGuardrails() {
        let prompt = ProfileAgentPrompt.make(
            profiles: [Profile(id: "personal-default", name: "Personal Daily", kind: .personal)],
            activeProfileID: "personal-default"
        )
        for phrase in [
            "Do not use MCP tools",
            "ghpr profile list --json",
            "ghpr profile --help",
            "ghpr profile export <id>",
            "ghpr profile apply <path|-> --id <profile-id> --revision N [--dry-run] [--json]",
            "ghpr profile apply <path|-> --id <profile-id> --revision N --dry-run",
            "ghpr profile import <path|-> --revision N",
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
        XCTAssertFalse(prompt.contains("kong"))
    }

    func testPromptFallsBackWhenActiveProfileIsMissing() throws {
        let prompt = ProfileAgentPrompt.make(
            profiles: [Profile(id: "personal-default", name: "Personal Daily", kind: .personal)],
            activeProfileID: "missing"
        )
        let json = try context(from: prompt)
        XCTAssertTrue(json["activeProfile"] is NSNull)
        XCTAssertEqual(json["existingProfileIDs"] as? [String], ["personal-default"])
    }
}

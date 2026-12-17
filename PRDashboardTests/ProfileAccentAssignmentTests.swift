import AppKit
import XCTest
@testable import PRDashboard

/// The accent a profile is drawn with. `accent` stays optional on disk — nil means automatic — and
/// the whole list is resolved in one pass so the panel bar, the switch menu and the Settings row
/// can never disagree. These tests pin the default, the avoidance rules, the deterministic
/// assignment and the "more profiles than swatches" continuation.
final class ProfileAccentAssignmentTests: XCTestCase {

    private func profile(_ id: String, accent: String? = nil, kind: ProfileKind = .personal) -> Profile {
        Profile(id: id, name: id, kind: kind, accent: accent)
    }

    private func signature(of color: NSColor) -> ProfileAccentSignature? {
        ProfileAccentPalette.signature(ofColor: color)
    }

    /// The hex a quick colour is actually painted with in the light system appearance. AppKit
    /// decides this, not a table in the app: on this machine `systemBlue` is `#0088FF` in Aqua.
    private func drawnHex(for accent: String) -> String {
        let color = ProfileAccent.color(for: accent)
        XCTAssertNotNil(color, "\(accent) is part of the vocabulary")
        var hex = ""
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            if let color, let signature = signature(of: color) {
                hex = String(format: "#%02X%02X%02X", signature.red, signature.green, signature.blue)
            }
        }
        return hex
    }

    private func drawnSignatures(for accent: String) -> Set<ProfileAccentSignature> {
        guard let color = ProfileAccent.color(for: accent) else { return [] }
        return ProfileAccentPalette.drawnSignatures(of: color)
    }

    /// The signature of the colour the app would draw for an accent string. Named colours are
    /// appearance-dependent (`systemBlue` renders differently in dark mode), so drawing is compared
    /// through the same `ProfileAccent` conversion the app uses.
    private func drawnSignature(for accent: String?) -> ProfileAccentSignature? {
        signature(of: ProfileAccent.color(for: accent) ?? .controlAccentColor)
    }

    // MARK: - Default

    func testAnUnsetAccentIsAutomaticAndTakesTheFirstFreeQuickColour() {
        let profiles = [profile("profile-a"), profile("profile-b")]
        let plan = ProfileAccentAssignment.plan(for: profiles)

        XCTAssertEqual(plan.accent(forProfileID: "profile-a"), "blue")
        XCTAssertEqual(plan.accent(forProfileID: "profile-b"), "teal",
                       "the second automatic profile must not repeat the first")
        XCTAssertEqual(
            ProfileAccentPalette.signature(forAccent: plan.accent(forProfileID: "profile-a")),
            ProfileAccentPalette.signature(forAccent: "blue")
        )
    }

    // MARK: - Manual colours are untouched

    func testManualAccentsNeverMoveAndAutomaticOnesAvoidThem() {
        let profiles = [
            profile("manual", accent: "red"),
            profile("auto"),
            profile("auto-2")
        ]
        let plan = ProfileAccentAssignment.plan(for: profiles)

        XCTAssertEqual(plan.accent(forProfileID: "manual"), "red", "a stored colour is data, not a default")
        XCTAssertEqual(plan.accent(forProfileID: "auto"), "blue")
        XCTAssertEqual(plan.accent(forProfileID: "auto-2"), "teal")
    }

    func testANameAndItsHexCountAsTheSameColour() {
        let blueHex = drawnHex(for: "blue")
        XCTAssertFalse(blueHex.isEmpty)
        let profiles = [
            profile("hex", accent: blueHex),
            profile("auto")
        ]
        let plan = ProfileAccentAssignment.plan(for: profiles)

        XCTAssertNotEqual(plan.accent(forProfileID: "auto"), "blue",
                          "\(blueHex) is what AppKit draws for blue; an automatic colour must skip it")
        XCTAssertEqual(plan.accent(forProfileID: "auto"), "teal")
    }

    func testManualAccentIsStoredTrimmedButKeepsItsSpelling() {
        let greenHex = drawnHex(for: "green")
        var stored = profile("manual", accent: "  \(greenHex) ")
        stored.accent = stored.accent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan = ProfileAccentAssignment.plan(for: [stored, profile("auto")])

        XCTAssertEqual(plan.accent(forProfileID: "manual"), greenHex)
        XCTAssertNotEqual(plan.accent(forProfileID: "auto"), "green",
                          "\(greenHex) is what AppKit draws for green; the automatic colour must skip it")
    }

    func testAnUnknownAccentDrawsTheSystemColourAndBlocksNothing() {
        let profiles = [
            profile("odd", accent: "chartreuse"),
            profile("auto")
        ]
        let plan = ProfileAccentAssignment.plan(for: profiles)

        XCTAssertNil(plan.accent(forProfileID: "odd"),
                     "a value this build does not understand falls back to the system accent")
        XCTAssertEqual(plan.accent(forProfileID: "auto"), "blue",
                       "an unknown value occupies no colour")
    }

    // MARK: - Several automatic profiles

    func testSeveralAutomaticProfilesGetDistinctColours() {
        let profiles = (0..<6).map { profile("auto-\($0)") }
        let plan = ProfileAccentAssignment.plan(for: profiles)
        let signatures = profiles.compactMap {
            ProfileAccentPalette.signature(forAccent: plan.accent(forProfileID: $0.id))
        }

        XCTAssertEqual(signatures.count, profiles.count)
        XCTAssertEqual(Set(signatures).count, profiles.count, "no two automatic profiles share a colour")
    }

    func testGeneratedColoursContinuePastTheQuickPaletteWithoutReusingAny() {
        let count = ProfileAccentPalette.quickColorNames.count + 8
        let profiles = (0..<count).map { profile("auto-\($0)") }
        let plan = ProfileAccentAssignment.plan(for: profiles)
        let accents = profiles.compactMap { plan.accent(forProfileID: $0.id) }

        XCTAssertEqual(accents.count, count, "every profile gets an accent, however long the list")
        let signatures = accents.compactMap(ProfileAccentPalette.signature(forAccent:))
        XCTAssertEqual(Set(signatures).count, count, "quick colours and generated ones never collide")

        let quick = Set(ProfileAccentPalette.quickColorNames)
        let generated = accents.filter { !quick.contains($0) }
        XCTAssertEqual(generated.count, 8, "past the swatches the assignment keeps generating")
        for value in generated {
            XCTAssertTrue(value.hasPrefix("#"), "\(value) is a generated hex colour")
            XCTAssertEqual(value.count, 7)
        }
    }

    func testAnAutomaticColourNeverMatchesWhatAppKitActuallyDraws() throws {
        for name in ProfileAccentPalette.namedAccentNames {
            let document = [profile("manual", accent: name), profile("auto")]
            let plan = ProfileAccentAssignment.plan(for: document)
            let assigned = try XCTUnwrap(plan.accent(forProfileID: "auto"))
            XCTAssertTrue(
                ProfileAccentPalette.signatures(forAccent: assigned)
                    .isDisjoint(with: drawnSignatures(for: name)),
                "automatic \(assigned) must not look like \(name) in either appearance"
            )
        }
    }

    func testTheSystemAccentFallbackOccupiesTheColourItDraws() throws {
        let odd = profile("odd", accent: "chartreuse")
        let auto = profile("auto")
        let plan = ProfileAccentAssignment.plan(for: [odd, auto])
        let assigned = try XCTUnwrap(plan.accent(forProfileID: "auto"))

        XCTAssertTrue(
            ProfileAccentPalette.signatures(forAccent: assigned)
                .isDisjoint(with: ProfileAccentPalette.drawnSignatures(of: .controlAccentColor)),
            "the fallback profile already draws the system accent, so automatic must not repeat it"
        )
    }

    func testALongAutomaticListTerminatesWithDistinctColours() {
        let count = ProfileAccentPalette.quickColorNames.count + 188
        let profiles = (0..<count).map { profile("auto-\($0)") }
        let plan = ProfileAccentAssignment.plan(for: profiles)
        let accents = profiles.compactMap { plan.accent(forProfileID: $0.id) }

        XCTAssertEqual(accents.count, count)
        let signatures = accents.compactMap { ProfileAccentPalette.signature(forAccent: $0) }
        XCTAssertEqual(Set(signatures).count, count, "the search never gives up before the window closes")
    }

    func testTheSearchKeepsCheckingPastTheQuickWindow() throws {
        // Occupy every quick colour, the whole pretty window and the very next candidate. The
        // automatic profile must still get a colour nobody uses — the first candidate past the
        // window is checked like any other, not handed out blind.
        let window = ProfileAccentPalette.generatedSearchLimit
        var profiles = ProfileAccentPalette.quickColorNames.map { profile("manual-\($0)", accent: $0) }
        profiles += (0..<window).map {
            profile("window-\($0)", accent: ProfileAccentPalette.generatedAccent(at: $0))
        }
        profiles.append(profile("edge", accent: ProfileAccentPalette.exhaustiveAccent(at: 0)))
        profiles.append(profile("auto"))

        let plan = ProfileAccentAssignment.plan(for: profiles)
        let assigned = try XCTUnwrap(plan.accent(forProfileID: "auto"))
        let occupied = Set(
            profiles.compactMap { $0.accent }
                .compactMap { ProfileAccentPalette.signature(forAccent: $0) }
        )

        XCTAssertFalse(
            ProfileAccentPalette.signatures(forAccent: assigned)
                .contains { occupied.contains($0) },
            "\(assigned) is already in use"
        )
        XCTAssertFalse(
            ProfileAccentPalette.signatures(forAccent: assigned)
                .contains(ProfileAccentPalette.signature(forAccent: "blue")!),
            "the quick colours are all taken"
        )
    }

    // MARK: - Reproducible

    func testTheSameDocumentAlwaysProducesTheSamePlan() {
        let tealHex = drawnHex(for: "teal")
        let profiles = [
            profile("a", accent: "purple"),
            profile("b"),
            profile("c"),
            profile("d", accent: tealHex)
        ]
        let first = ProfileAccentAssignment.plan(for: profiles)
        let second = ProfileAccentAssignment.plan(for: profiles)

        for profile in profiles {
            XCTAssertEqual(first.accent(forProfileID: profile.id), second.accent(forProfileID: profile.id))
        }
        XCTAssertEqual(first.accent(forProfileID: "b"), "blue",
                       "purple and teal are taken, so the first automatic profile gets blue")
        XCTAssertEqual(first.accent(forProfileID: "c"), "cyan")
    }

    // MARK: - Assignment for a draft and for a profile that is not saved yet

    func testSwitchingBackToAutomaticReusesTheColourThatProfileWouldBeAssigned() {
        let profiles = [
            profile("manual", accent: "purple"),
            profile("other", accent: "blue")
        ]
        let automatic = ProfileAccentAssignment.automaticAccent(forProfileID: "manual", among: profiles)

        XCTAssertNotEqual(automatic, "blue", "another profile's manual colour still blocks")
        XCTAssertNotEqual(automatic, "purple",
                          "the profile's own manual colour stops counting once it goes automatic")
        XCTAssertEqual(automatic, "teal")
    }

    func testANewProfileIsAssignedAfterEveryExistingProfile() {
        let profiles = [
            profile("a"),
            profile("b", accent: "green")
        ]
        let automatic = ProfileAccentAssignment.automaticAccent(forProfileID: nil, among: profiles)

        XCTAssertEqual(automatic, "teal", "blue is taken by a, green by b")
    }

    // MARK: - Round trip through the store

    func testCreatingWithNoAccentStoresAutomaticAndReadsBackAsAColour() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("accent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)

        let snapshot = store.snapshot()
        let created = try store.createProfile(
            ProfileDraft(id: "second", name: "Second", kind: .personal),
            expectedRevision: snapshot.revision
        )
        let written = try XCTUnwrap(created.document.profile(id: "second"))

        XCTAssertNil(written.accent, "automatic is absence of an accent, not a colour written to disk")
        let plan = ProfileAccentAssignment.plan(for: created.document.profiles)
        XCTAssertEqual(plan.accent(forProfileID: ProfilesDocument.defaultProfileID), "blue",
                       "the seeded Personal Daily is first in file order, so it takes blue")
        XCTAssertEqual(plan.accent(forProfileID: "second"), "teal")

        let edited = try store.updateProfile(
            id: "second",
            draft: ProfileDraft(id: "second", name: "Second", kind: .personal, accent: "green"),
            expectedRevision: created.revision
        )
        XCTAssertEqual(edited.document.profile(id: "second")?.accent, "green")

        let backToAuto = try store.updateProfile(
            id: "second",
            draft: ProfileDraft(id: "second", name: "Second", kind: .personal, accent: nil),
            expectedRevision: edited.revision
        )
        XCTAssertNil(backToAuto.document.profile(id: "second")?.accent)
        let reapplied = ProfileAccentAssignment.plan(for: backToAuto.document.profiles)
        XCTAssertEqual(reapplied.accent(forProfileID: "second"), "teal",
                       "blue belongs to the seeded profile, so the automatic one moves to teal")
    }

    // MARK: - The switcher reads the committed document

    @MainActor
    func testTheSwitcherPaintsTheCommittedDocumentsEffectiveColours() {
        let profiles = [
            profile("first"),
            profile("second", accent: "orange"),
            profile("third")
        ]
        let document = ProfilesDocument(activeProfileID: "first", profiles: profiles)
        let model = ProfilePillModel()
        model.refresh(from: document)

        let plan = ProfileAccentAssignment.plan(for: profiles)
        XCTAssertEqual(model.switchColors.count, 3)
        for (index, profile) in profiles.enumerated() {
            XCTAssertEqual(
                signature(of: model.switchColors[index]),
                drawnSignature(for: plan.accent(forProfileID: profile.id)),
                "the switch strip paints the colour the plan resolves"
            )
        }
        XCTAssertEqual(
            signature(of: model.accentBarColor),
            drawnSignature(for: "blue"),
            "the bar paints the active profile's automatic colour"
        )
    }

    @MainActor
    func testASavedColourChangeReachesTheBarWithoutSwitchingProfile() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("accent-pill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        let model = ProfilePillModel()
        model.refresh(from: store.snapshot().document)
        XCTAssertEqual(
            signature(of: model.accentBarColor),
            drawnSignature(for: "blue"),
            "the seeded profile starts on the first automatic colour"
        )

        let initial = store.snapshot()
        let edited = try store.updateProfile(
            id: ProfilesDocument.defaultProfileID,
            draft: ProfileDraft(
                id: ProfilesDocument.defaultProfileID,
                name: ProfilesDocument.defaultProfileName,
                kind: .personal,
                accent: "pink"
            ),
            expectedRevision: initial.revision
        )
        // What AppDelegate.adoptCommittedProfiles does with the snapshot the save produced: the
        // same committed document feeds the bar, and the active id has not changed.
        model.refresh(from: edited.document)

        XCTAssertEqual(
            signature(of: model.accentBarColor),
            drawnSignature(for: "pink"),
            "a saved colour reaches the bar even though no profile was switched"
        )
    }
}

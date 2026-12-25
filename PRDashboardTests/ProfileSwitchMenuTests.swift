import AppKit
import XCTest
@testable import PRDashboard

/// The profile switch is one list reached three ways: the status item's right-click, the panel's top
/// accent bar, and ⌘P. These tests pin the list, the active mark and the colour fallback — the parts
/// that must agree across the three entries.
@MainActor
final class ProfileSwitchMenuTests: XCTestCase {
    private func makeModel(
        profiles: [Profile],
        active: String
    ) -> ProfilePillModel {
        let model = ProfilePillModel()
        model.refresh(from: ProfilesDocument(activeProfileID: active, profiles: profiles))
        return model
    }

    private func twoProfiles() -> [Profile] {
        [
            Profile(id: "profile-a", name: "Demo Gateway", kind: .personal),
            Profile(id: "profile-b", name: "Team", kind: .team, accent: "green")
        ]
    }

    // MARK: - The list itself

    func testSwitchItemsKeepFileOrderAndMarkTheActiveProfile() {
        let model = makeModel(profiles: twoProfiles(), active: "profile-b")
        XCTAssertEqual(
            model.switchItems,
            [
                ProfileSwitchItem(id: "profile-a", name: "Demo Gateway", isActive: false),
                ProfileSwitchItem(id: "profile-b", name: "Team", isActive: true)
            ]
        )
    }

    func testSwitchItemsMarkNothingWhenTheActiveIDIsUnknown() {
        let model = makeModel(profiles: twoProfiles(), active: "missing")
        XCTAssertEqual(model.switchItems.filter(\.isActive), [])
        XCTAssertNil(model.activeProfile, "an id the file does not list has no profile to paint")
    }

    // MARK: - The menu

    func testMenuIsAbsentWithOneProfile() {
        let model = makeModel(
            profiles: [Profile(id: "profile-a", name: "Only", kind: .personal)],
            active: "profile-a"
        )
        XCTAssertNil(ProfileSwitchMenu.makeMenu(model: model))
    }

    func testMenuListsEveryProfileWithACheckmarkOnTheActiveOne() throws {
        let model = makeModel(profiles: twoProfiles(), active: "profile-b")
        let menu = try XCTUnwrap(ProfileSwitchMenu.makeMenu(model: model))

        XCTAssertEqual(menu.items.map(\.title), ["Demo Gateway", "Team"])
        XCTAssertEqual(menu.items.map(\.state), [.off, .on])
        XCTAssertEqual(menu.items.map { $0.representedObject as? String }, ["profile-a", "profile-b"])
    }

    func testChoosingAnItemRunsTheSameSelectCallbackTheSwitcherUses() throws {
        let model = makeModel(profiles: twoProfiles(), active: "profile-a")
        var chosen: [String] = []
        model.onSelect = { chosen.append($0) }
        let menu = try XCTUnwrap(ProfileSwitchMenu.makeMenu(model: model))

        menu.performActionForItem(at: 1)

        XCTAssertEqual(chosen, ["profile-b"], "the menu calls onSelect, like the old pill did")
    }

    // MARK: - The accent bar

    func testAccentBarColourResolvesNamesAndHex() {
        XCTAssertEqual(ProfileAccent.color(for: "green"), .systemGreen)
        XCTAssertEqual(ProfileAccent.color(for: " Green "), .systemGreen, "the value is trimmed and case-folded")
        XCTAssertEqual(ProfileAccent.color(for: "#FF8800")?.usingColorSpace(.sRGB)?.redComponent ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(ProfileAccent.color(for: "ff8800")?.usingColorSpace(.sRGB)?.greenComponent ?? -1, 136.0 / 255, accuracy: 0.001)
    }

    func testAnUnsetAccentIsAutomaticWhileAnUnknownOneDrawsTheSystemAccent() {
        XCTAssertNil(ProfileAccent.color(for: nil))
        XCTAssertNil(ProfileAccent.color(for: "   "))
        XCTAssertNil(ProfileAccent.color(for: "chartreuse"), "an unknown name is not guessed at")
        XCTAssertNil(ProfileAccent.color(for: "#FF88"), "a short hex is not a colour")

        // No accent means automatic: the bar takes the first colour the rest of the list leaves
        // free, not the system accent.
        let automatic = makeModel(
            profiles: [Profile(id: "profile-a", name: "Only", kind: .personal)],
            active: "profile-a"
        )
        XCTAssertEqual(automatic.accentBarColor, .systemBlue)

        // A value this build does not understand is still drawn with the system accent.
        let unknown = makeModel(
            profiles: [Profile(id: "profile-a", name: "Only", kind: .personal, accent: "chartreuse")],
            active: "profile-a"
        )
        XCTAssertEqual(unknown.accentBarColor, .controlAccentColor)
    }

    func testTheBarSplitsEquallyAndClampsTheActiveSlice() {
        let bounds = NSRect(x: 0, y: 0, width: 100, height: 44)

        let left = ProfileAccentBarView.segmentRect(index: 0, count: 2, inBounds: bounds)
        let right = ProfileAccentBarView.segmentRect(index: 1, count: 2, inBounds: bounds)
        XCTAssertEqual(left.width, right.width, accuracy: 0.001, "two profiles are two equal halves")
        XCTAssertEqual(left.minX, 0.5, accuracy: 0.001, "the strip keeps its half-point side inset")
        XCTAssertEqual(right.minX, 50, accuracy: 0.001, "the second half starts in the middle")

        let thirds = (0..<3).map { ProfileAccentBarView.segmentRect(index: $0, count: 3, inBounds: bounds) }
        XCTAssertEqual(thirds[2].width, (100 - 1) / 3, accuracy: 0.001, "three profiles are three thirds")
        XCTAssertEqual(thirds[2].minX, 0.5 + 2 * (100 - 1) / 3, accuracy: 0.001)

        XCTAssertEqual(
            ProfileAccentBarView.segmentRect(index: 9, count: 2, inBounds: bounds),
            right,
            "an index outside the list is clamped rather than drawn off the strip"
        )
    }

    func testAHiddenCaptionWaitsTheHoverDelay() {
        XCTAssertEqual(
            ProfileAccentBarView.captionShowPlan(isHidden: true, alpha: 0, hasPendingShow: false),
            .schedule,
            "fully hidden: the 300ms hover delay still applies"
        )
    }

    func testACaptionFadingOutComesStraightBack() {
        XCTAssertEqual(
            ProfileAccentBarView.captionShowPlan(isHidden: false, alpha: 0.4, hasPendingShow: false),
            .restoreNow,
            "mid fade, the 100ms animation must not be left to finish before a delayed show"
        )
        XCTAssertEqual(
            ProfileAccentBarView.captionShowPlan(isHidden: false, alpha: 0.0015, hasPendingShow: false),
            .restoreNow
        )
    }

    func testACaptionAlreadyShowingOrAlreadyQueuedIsLeftAlone() {
        XCTAssertEqual(
            ProfileAccentBarView.captionShowPlan(isHidden: false, alpha: 1, hasPendingShow: false),
            .visible
        )
        XCTAssertEqual(
            ProfileAccentBarView.captionShowPlan(isHidden: true, alpha: 0, hasPendingShow: true),
            .none,
            "a second movement during the delay does not restart the timer"
        )
    }

    func testAccentBarFollowsTheActiveProfile() {
        let model = makeModel(profiles: twoProfiles(), active: "profile-a")
        XCTAssertEqual(model.accentBarColor, .systemBlue, "profile-a stores no accent, so it is automatic")

        model.refresh(from: ProfilesDocument(activeProfileID: "profile-b", profiles: twoProfiles()))
        XCTAssertEqual(model.accentBarColor, .systemGreen)
    }

    // MARK: - Hover expansion and slice switching

    func testSegmentIndexMapsThePointerToTheSliceItIsOver() {
        let bounds = NSRect(x: 0, y: 0, width: 100, height: 44)

        XCTAssertEqual(ProfileAccentBarView.segmentIndex(at: NSPoint(x: 10, y: 2), count: 2, inBounds: bounds), 0)
        XCTAssertEqual(ProfileAccentBarView.segmentIndex(at: NSPoint(x: 60, y: 2), count: 2, inBounds: bounds), 1)
        XCTAssertEqual(ProfileAccentBarView.segmentIndex(at: NSPoint(x: 0.5, y: 2), count: 3, inBounds: bounds), 0)
        XCTAssertEqual(ProfileAccentBarView.segmentIndex(at: NSPoint(x: 33.5, y: 2), count: 3, inBounds: bounds), 1)
        XCTAssertEqual(ProfileAccentBarView.segmentIndex(at: NSPoint(x: 66.5, y: 2), count: 3, inBounds: bounds), 2)

        XCTAssertNil(
            ProfileAccentBarView.segmentIndex(at: NSPoint(x: 0, y: 2), count: 2, inBounds: bounds),
            "left of the strip's own side inset is outside every slice"
        )
        XCTAssertNil(
            ProfileAccentBarView.segmentIndex(at: NSPoint(x: 100, y: 2), count: 2, inBounds: bounds),
            "the far edge belongs to no slice"
        )
        XCTAssertNil(ProfileAccentBarView.segmentIndex(at: NSPoint(x: 10, y: 2), count: 0, inBounds: bounds))
    }

    func testOnlyTheTopHotZoneClaimsLeftClicks() {
        XCTAssertTrue(ProfileAccentBarView.isInHoverZone(NSPoint(x: 10, y: 0)))
        XCTAssertTrue(
            ProfileAccentBarView.isInHoverZone(NSPoint(x: 10, y: ProfileAccentBarView.hoverZoneHeight)),
            "the hot zone ends exactly at 12pt, strip-only inset or not"
        )
        XCTAssertFalse(
            ProfileAccentBarView.isInHoverZone(NSPoint(x: 10, y: ProfileAccentBarView.hoverZoneHeight + 0.5)),
            "below the hot zone the panel keeps its left clicks"
        )
        XCTAssertFalse(ProfileAccentBarView.isInHoverZone(NSPoint(x: 10, y: -1)))
    }

    func testTheExpandedStripLeavesTheActiveSliceFullAndBrightensTheHoveredOne() {
        XCTAssertEqual(ProfileAccentBarView.segmentAlpha(index: 0, active: 0, hovered: 1), 0.85)
        XCTAssertEqual(
            ProfileAccentBarView.segmentAlpha(index: 1, active: 0, hovered: 1),
            ProfileAccentBarView.hoveredSegmentAlpha
        )
        XCTAssertEqual(
            ProfileAccentBarView.segmentAlpha(index: 1, active: 0, hovered: nil),
            ProfileAccentBarView.inactiveSegmentAlpha,
            "resting slices stay faint until the pointer reaches them"
        )
        XCTAssertLessThan(ProfileAccentBarView.inactiveSegmentAlpha, ProfileAccentBarView.hoveredSegmentAlpha)
        XCTAssertLessThan(ProfileAccentBarView.hoveredSegmentAlpha, ProfileAccentBarView.activeSegmentAlpha)
    }

    func testAClickSwitchesOnlyToAnotherSlice() {
        let ids = ["profile-a", "profile-b"]
        XCTAssertEqual(
            ProfileAccentBarView.switchTarget(hoveredSegment: 1, activeSegment: 0, ids: ids),
            "profile-b"
        )
        XCTAssertNil(
            ProfileAccentBarView.switchTarget(hoveredSegment: 0, activeSegment: 0, ids: ids),
            "clicking the active slice is a no-op"
        )
        XCTAssertNil(ProfileAccentBarView.switchTarget(hoveredSegment: nil, activeSegment: 0, ids: ids))
        XCTAssertNil(ProfileAccentBarView.switchTarget(hoveredSegment: 5, activeSegment: 0, ids: ids))
    }

    func testCaptionFollowsTheHoveredSliceIncludingItsMuteFlag() {
        XCTAssertEqual(
            ProfileAccentBarView.captionTarget(
                hoveredSegment: 1,
                names: ["Demo Gateway", "Team"],
                muted: [false, true],
                activeName: "Demo Gateway",
                activeMuted: false
            ),
            .init(name: "Team", isMuted: true),
            "the caption names the slice under the pointer, with its own mute badge"
        )
        XCTAssertEqual(
            ProfileAccentBarView.captionTarget(
                hoveredSegment: nil,
                names: ["Demo Gateway", "Team"],
                muted: [false, true],
                activeName: "Demo Gateway",
                activeMuted: false
            ),
            .init(name: "Demo Gateway", isMuted: false),
            "in the hot zone but off a slice: the active profile's caption"
        )
        XCTAssertEqual(
            ProfileAccentBarView.captionTarget(
                hoveredSegment: 9,
                names: ["Demo Gateway", "Team"],
                muted: [false, true],
                activeName: "Demo Gateway",
                activeMuted: true
            ),
            .init(name: "Demo Gateway", isMuted: true),
            "an index past the list falls back rather than reading out of bounds"
        )
    }

    func testEverySliceCarriesItsOwnColourAndMuteFlag() {
        let model = makeModel(profiles: twoProfiles(), active: "profile-a")
        XCTAssertEqual(model.switchColors, [.systemBlue, .systemGreen])
        XCTAssertEqual(model.switchMutedFlags, [false, false])
    }

    func testTheSharedHitRuleClaimsLeftClicksOnlyInTheTopTwelvePoints() {
        let bounds = NSRect(x: 0, y: 0, width: 100, height: 44)
        let inside = ProfileAccentBarView.hoverZoneHeight

        XCTAssertEqual(
            ProfileAccentBarView.pointerRole(
                for: .left, at: NSPoint(x: 10, y: inside), showsBar: true, segmentCount: 2, inBounds: bounds
            ),
            .switchProfile
        )
        XCTAssertNil(
            ProfileAccentBarView.pointerRole(
                for: .left, at: NSPoint(x: 10, y: inside + 0.5), showsBar: true, segmentCount: 2, inBounds: bounds
            ),
            "one point below the hot zone the panel keeps the click"
        )
        XCTAssertNil(
            ProfileAccentBarView.pointerRole(
                for: .left, at: NSPoint(x: 0, y: 2), showsBar: true, segmentCount: 2, inBounds: bounds
            ),
            "outside the strip's horizontal span there is no slice to switch to"
        )
        XCTAssertNil(
            ProfileAccentBarView.pointerRole(
                for: .left, at: NSPoint(x: 10, y: 2), showsBar: false, segmentCount: 1, inBounds: bounds
            ),
            "a single profile keeps its left clicks"
        )
    }

    func testTheSharedHitRuleClaimsRightClicksAcrossTheWholeHeaderBand() {
        let bounds = NSRect(x: 0, y: 0, width: 100, height: 44)
        XCTAssertEqual(
            ProfileAccentBarView.pointerRole(
                for: .right, at: NSPoint(x: 0, y: ProfileAccentBarView.hitHeight),
                showsBar: true, segmentCount: 2, inBounds: bounds
            ),
            .openMenu
        )
        XCTAssertNil(
            ProfileAccentBarView.pointerRole(
                for: .right, at: NSPoint(x: 0, y: ProfileAccentBarView.hitHeight + 0.5),
                showsBar: true, segmentCount: 2, inBounds: bounds
            ),
            "below the 44pt band the right click belongs to something else"
        )
        XCTAssertEqual(
            ProfileAccentBarView.pointerRole(
                for: .right, at: NSPoint(x: 0, y: 0),
                showsBar: false, segmentCount: 1, inBounds: bounds
            ),
            .openMenu,
            "even with one profile the way into Manage Profiles stays"
        )
    }

    func testRightClicksOverATextInputBypassTheBar() {
        XCTAssertTrue(
            ProfileAccentBarView.isOverTextInput(at: .zero, hit: { _ in NSTextField() }),
            "the search field keeps its own editing menu"
        )
        XCTAssertTrue(ProfileAccentBarView.isOverTextInput(at: .zero, hit: { _ in NSTextView() }))
        XCTAssertFalse(ProfileAccentBarView.isOverTextInput(at: .zero, hit: { _ in NSView() }))
        XCTAssertFalse(ProfileAccentBarView.isOverTextInput(at: .zero, hit: { _ in nil }))
    }

    func testTheCaptionSitsFourPointsBelowTheExpandedStrip() {
        XCTAssertEqual(ProfileAccentBarView.captionTop(expanded: true), 0.5 + 6 + 4, accuracy: 0.001)
        XCTAssertEqual(ProfileAccentBarView.captionTop(expanded: false), 0.5 + 3 + 4, accuracy: 0.001)
        XCTAssertEqual(
            ProfileAccentBarView.captionTop(expanded: true)
                - (ProfileAccentBarView.topInset + ProfileAccentBarView.hoverHeight),
            ProfileAccentBarView.captionGap
        )
    }

    func testOnlyAStripWithARealChoiceExpands() {
        XCTAssertTrue(ProfileAccentBarView.canExpand(showsBar: true, segmentCount: 2))
        XCTAssertTrue(ProfileAccentBarView.canExpand(showsBar: true, segmentCount: 3))
        XCTAssertFalse(
            ProfileAccentBarView.canExpand(showsBar: true, segmentCount: 1),
            "a single profile keeps the bar hidden"
        )
        XCTAssertFalse(
            ProfileAccentBarView.canExpand(showsBar: false, segmentCount: 2),
            "the hidden bar cannot expand either"
        )
    }

    func testMovingBetweenSlicesDoesNotRestartTheExpansion() {
        XCTAssertFalse(
            ProfileAccentBarView.shouldChangeExpansion(isExpanded: true, expanded: true),
            "horizontal movement inside the hot zone only repaints and retargets the caption"
        )
        XCTAssertTrue(ProfileAccentBarView.shouldChangeExpansion(isExpanded: false, expanded: true))
        XCTAssertTrue(ProfileAccentBarView.shouldChangeExpansion(isExpanded: true, expanded: false))
    }

    // MARK: - The status-item menu

    func testStatusMenuFlattensTheProfileListAtItsTopOnlyWhenThereIsAChoice() throws {
        let model = makeModel(profiles: twoProfiles(), active: "profile-a")
        let controller = StatusBarController(
            popover: NSPopover(),
            onWillShow: {},
            onWillClose: {},
            onCheckForUpdates: {},
            onMarkAllAsRead: {}
        )
        controller.profileSectionProvider = { ProfileSwitchMenu.makeContent(model: model) }

        let menu = controller.makeContextMenu()
        // Layout: Demo Gateway, Team, separator, version, separator, Updates, separator,
        // Command Palette…, separator, Mark All…, separator, Quit — a flat list at the top,
        // no submenu to hover through.
        XCTAssertEqual(
            menu.items.prefix(3).map(\.title),
            ["Demo Gateway", "Team", ""]
        )
        XCTAssertEqual(menu.items[0].state, .on)
        XCTAssertEqual(menu.items[1].state, .off)
        XCTAssertFalse(menu.items.contains { $0.submenu != nil })

        // One profile: the same menu the app had before profiles existed.
        let single = makeModel(
            profiles: [Profile(id: "profile-a", name: "Only", kind: .personal)],
            active: "profile-a"
        )
        controller.profileSectionProvider = { ProfileSwitchMenu.makeContent(model: single) }
        let plain = controller.makeContextMenu()
        XCTAssertEqual(plain.items.count, 9)
        XCTAssertFalse(plain.items.contains { $0.submenu != nil })
    }

    func testManageProfilesEntryOpensSettingsFromBothMenus() throws {
        let model = makeModel(profiles: twoProfiles(), active: "profile-a")
        var opened = 0

        let panelMenu = try XCTUnwrap(
            ProfileSwitchMenu.makeMenu(model: model, onManageProfiles: { opened += 1 })
        )
        XCTAssertEqual(panelMenu.items.map(\.title), ["Demo Gateway", "Team", "", "Manage Profiles…"])
        panelMenu.performActionForItem(at: 3)
        XCTAssertEqual(opened, 1)

        let controller = StatusBarController(
            popover: NSPopover(),
            onWillShow: {},
            onWillClose: {},
            onCheckForUpdates: {},
            onMarkAllAsRead: {}
        )
        controller.profileSectionProvider = {
            ProfileSwitchMenu.makeContent(model: model, onManageProfiles: { opened += 1 })
        }
        let statusMenu = controller.makeContextMenu()
        XCTAssertEqual(statusMenu.items[3].title, "Manage Profiles…", "the manage entry closes the profile list")
        XCTAssertEqual(opened, 1, "building the list does not open anything by itself")
        statusMenu.performActionForItem(at: 3)
        XCTAssertEqual(opened, 2, "the status menu's own entry runs the same command")
    }

    func testOneProfileStillReachesManageProfiles() throws {
        let model = makeModel(
            profiles: [Profile(id: "profile-a", name: "Only", kind: .personal)],
            active: "profile-a"
        )
        var opened = 0
        let controller = StatusBarController(
            popover: NSPopover(),
            onWillShow: {},
            onWillClose: {},
            onCheckForUpdates: {},
            onMarkAllAsRead: {}
        )
        controller.profileSectionProvider = {
            ProfileSwitchMenu.makeContent(model: model, onManageProfiles: { opened += 1 })
        }

        let menu = controller.makeContextMenu()
        XCTAssertEqual(menu.items.first?.title, "Manage Profiles…", "no switch list, but the way in stays")
        XCTAssertFalse(menu.items.contains { $0.title == "Only" })
        menu.performActionForItem(at: 0)
        XCTAssertEqual(opened, 1)

        let panelMenu = try XCTUnwrap(
            ProfileSwitchMenu.makeMenu(model: model, onManageProfiles: { opened += 1 })
        )
        XCTAssertEqual(panelMenu.items.map(\.title), ["Manage Profiles…"])
        panelMenu.performActionForItem(at: 0)
        XCTAssertEqual(opened, 2)
    }

    func testStatusMenuWithoutAProviderIsUnchanged() {
        let controller = StatusBarController(
            popover: NSPopover(),
            onWillShow: {},
            onWillClose: {},
            onCheckForUpdates: {},
            onMarkAllAsRead: {}
        )
        let menu = controller.makeContextMenu()
        XCTAssertEqual(menu.items.count, 9)
        XCTAssertFalse(menu.items.contains { $0.title == "Switch Profile" })
    }
}

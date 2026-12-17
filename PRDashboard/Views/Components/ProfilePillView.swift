import AppKit
import SwiftUI

/// One entry of the profile switch menu, in the order the file lists the profiles.
struct ProfileSwitchItem: Equatable {
    let id: String
    let name: String
    let isActive: Bool
}

/// The state behind the panel's profile switcher.
///
/// The switcher is no longer a row of pills: the panel shows a thin accent bar at its top and the
/// profile list lives in a menu reached from the status item, the panel's top bar, or ⌘P. This model
/// still owns no switching behaviour — it renders the profiles the app loaded and calls back with
/// the id that was chosen. The switch itself (the compare-and-swap write, then the activation
/// entry) happens in `AppDelegate`, so the model never touches the store.
@MainActor
final class ProfilePillModel: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfileID: String = ""

    /// Called with the tapped profile's id. Set by whoever owns the switch.
    var onSelect: ((String) -> Void)?

    /// S1: one profile keeps the old panel; the row only appears for a real choice.
    var showsSwitcher: Bool { profiles.count >= 2 }

    /// The menu's contents: every profile, in file order, with the active one marked.
    var switchItems: [ProfileSwitchItem] {
        profiles.map {
            ProfileSwitchItem(id: $0.id, name: $0.name, isActive: $0.id == activeProfileID)
        }
    }

    /// The active profile, or `nil` when the document names one the file does not list.
    var activeProfile: Profile? {
        profiles.first { $0.id == activeProfileID }
    }

    /// The active profile silences notifications (`focus_mute`); the bar's caption says so with a
    /// slashed bell, because a muted profile that looks exactly like a loud one is a trap.
    var activeProfileIsMuted: Bool {
        activeProfile?.notificationMode == .focusMute
    }

    /// One `false`/`true` per profile in the same order as `switchItems`: whether that profile
    /// silences notifications. The strip's caption follows the slice under the pointer, so it needs
    /// every profile's flag, not just the active one's.
    var switchMutedFlags: [Bool] {
        profiles.map { $0.notificationMode == .focusMute }
    }

    /// One colour per profile in `switchItems` order. The strip paints the active slice in its own
    /// accent and shows the others faintly while it is expanded.
    ///
    /// The colours come from the document the model holds — the one the app just committed — never
    /// from a Settings draft, so an edit that has not been saved cannot repaint the bar. Automatic
    /// accents are resolved here for the whole list, which is what keeps two automatic profiles
    /// from drawing the same colour.
    var switchColors: [NSColor] {
        let plan = ProfileAccentAssignment.plan(for: profiles)
        return profiles.map { plan.color(forProfileID: $0.id) }
    }

    /// What the top bar paints. An accent the file sets but this build does not understand falls
    /// back to the system accent colour rather than inventing one.
    var accentBarColor: NSColor {
        guard let id = activeProfile?.id else { return .controlAccentColor }
        return ProfileAccentAssignment.effectiveColor(forProfileID: id, among: profiles)
    }

    /// Re-read the committed profiles from the store. Called at startup and after a switch.
    func refresh(from store: ProfileStore) {
        refresh(from: store.snapshot().document)
    }

    /// Set the model from a document the caller already holds. The activation entry uses this so
    /// the highlight comes from the same document the gate adopted — not a second read that could
    /// have moved on and would highlight one profile while the gate armed another.
    func refresh(from document: ProfilesDocument) {
        profiles = document.profiles
        activeProfileID = document.activeProfileID
    }
}

/// Turns the file's `accent` string into a colour.
///
/// The profile file has always carried `accent` as an optional string but never defined its
/// vocabulary. The bar accepts the names macOS uses for its standard colours plus `#RRGGBB` /
/// `#RRGGBBAA` hex, so an existing file that stored either keeps working. Anything else resolves
/// to `nil` and the caller draws the system accent. A profile that stores no accent at all is
/// automatic: `ProfileAccentAssignment` gives it a colour that avoids the rest of the list.
enum ProfileAccent {
    private static let named: [String: NSColor] = [
        "blue": .systemBlue,
        "teal": .systemTeal,
        "cyan": .systemCyan,
        "green": .systemGreen,
        "mint": .systemMint,
        "yellow": .systemYellow,
        "orange": .systemOrange,
        "red": .systemRed,
        "pink": .systemPink,
        "purple": .systemPurple,
        "indigo": .systemIndigo,
        "brown": .systemBrown,
        "gray": .systemGray,
        "grey": .systemGray,
        "graphite": .systemGray
    ]

    static func color(for value: String?) -> NSColor? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        let key = raw.lowercased()
        if let system = named[key] { return system }
        return hexColor(key)
    }

    private static func hexColor(_ value: String) -> NSColor? {
        var digits = value
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6 || digits.count == 8,
              digits.allSatisfy(\.isHexDigit),
              let packed = UInt32(digits, radix: 16)
        else { return nil }
        let hasAlpha = digits.count == 8
        let red = CGFloat((packed >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let green = CGFloat((packed >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let blue = CGFloat((packed >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let alpha = hasAlpha ? CGFloat(packed & 0xFF) / 255 : 1
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

/// The one switch action, kept out of `AppDelegate` so it can be tested without standing up the
/// whole app.
enum ProfileSwitch {
    struct Receipt {
        let before: UInt64
        let written: ProfilesSnapshot
    }

    /// Commits the choice with the same compare-and-swap the CLI uses, then runs the activation
    /// entry.
    ///
    /// A same-id `use` writes nothing and does not bump the revision — the store short-circuits it
    /// internally — but the activation entry still runs, so tapping the pill that is already active
    /// re-arms and reloads. That is the user's only way to retry a profile whose views failed to
    /// load, so this function must not pre-check "already active" and skip activation.
    ///
    /// A conflict or an unknown profile throws *before* `activate` runs, so nothing is armed when
    /// the file did not change.
    @discardableResult
    static func commit(_ profileID: String, in store: ProfileStore, activate: () -> Void) throws -> Receipt {
        let snapshot = store.snapshot()
        let written = try store.use(profileID: profileID, expectedRevision: snapshot.revision)
        activate()
        return Receipt(before: snapshot.revision, written: written)
    }
}

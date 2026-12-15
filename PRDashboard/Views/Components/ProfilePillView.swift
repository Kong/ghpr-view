import SwiftUI

/// The profile switcher shown at the top of the menu-bar panel (§3.2 S1/S2).
///
/// S1: a build with one profile shows nothing — the panel looks exactly as it did before the
/// feature existed. S2: two or more profiles show a row of pills with the active one highlighted.
///
/// The view owns no state of its own: it renders the profiles the app loaded and calls back with
/// the id the person tapped. The switch itself — the compare-and-swap write, then the activation
/// entry — happens in `AppDelegate`, so this view never touches the store.
@MainActor
final class ProfilePillModel: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfileID: String = ""

    /// Called with the tapped profile's id. Set by whoever owns the switch.
    var onSelect: ((String) -> Void)?

    /// S1: one profile keeps the old panel; the row only appears for a real choice.
    var showsSwitcher: Bool { profiles.count >= 2 }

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

struct ProfilePillView: View {
    @ObservedObject var model: ProfilePillModel

    var body: some View {
        if model.showsSwitcher {
            HStack(spacing: 6) {
                ForEach(model.profiles, id: \.id) { profile in
                    let isActive = profile.id == model.activeProfileID
                    Button {
                        model.onSelect?(profile.id)
                    } label: {
                        Text(profile.name)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .font(.caption.weight(isActive ? .semibold : .regular))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(
                                    isActive
                                        ? Color.accentColor.opacity(0.22)
                                        : Color.primary.opacity(0.06)
                                )
                            )
                            .overlay(
                                Capsule().stroke(
                                    isActive ? Color.accentColor.opacity(0.55) : Color.clear,
                                    lineWidth: 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(profile.name)
                    .accessibilityIdentifier("profile-pill-\(profile.id)")
                    .accessibilityAddTraits(isActive ? [.isSelected] : [])
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .accessibilityIdentifier("profile-pill-row")
        }
    }
}

/// The one switch action, kept out of `AppDelegate` so it can be tested without standing up the
/// whole app.
enum ProfileSwitch {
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
    static func commit(_ profileID: String, in store: ProfileStore, activate: () -> Void) throws {
        let snapshot = store.snapshot()
        _ = try store.use(profileID: profileID, expectedRevision: snapshot.revision)
        activate()
    }
}

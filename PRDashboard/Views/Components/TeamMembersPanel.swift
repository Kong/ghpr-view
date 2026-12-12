import SwiftUI

// MARK: - Settings · the team roster and its SLAs
//
// The roster has four states (§2.3 + errata E8/E9) and only one of them is "here are the members".
// This file turns `ResolvedMembers` into something a view can draw without judging anything: an
// empty roster and an unavailable roster are different facts, and only the unavailable one may use
// an empty state that says "no team", because the other one really is a team of nobody.

struct TeamMembersDisplay: Equatable {
    struct Row: Equatable {
        let login: String
        /// What to show as the person's name: the resolved display name, or the login.
        let title: String
        /// Nil means no SLA has been set — shown as `—`, never as a default of 0 hours.
        let slaHours: Int?
    }

    enum State: Equatable {
        /// No roster can be produced at all. The page shows an empty state, not "0 members".
        case unavailable
        /// There is a roster. `stale` means it came from an expired sync (state 2).
        case members(stale: Bool)
    }

    let state: State
    let rows: [Row]
    /// Human-readable reasons, in the order the resolution produced them.
    let notes: [String]

    init(_ resolved: ResolvedMembers) {
        notes = resolved.diagnostics.map(\.message)
        if resolved.isUnavailable {
            state = .unavailable
            rows = []
        } else {
            state = .members(stale: resolved.isStale)
            rows = resolved.members.map {
                Row(login: $0.login, title: $0.displayName ?? $0.login, slaHours: $0.slaHours)
            }
        }
    }

    /// A visible member count, or nil when there is no roster to count. Deliberately nil rather than
    /// 0 for the unavailable state: "we could not read the roster" is not "nobody is on the team".
    var memberCount: Int? {
        if case .members = state { return rows.count }
        return nil
    }
}

struct TeamMembersSettingsSection: View {
    let display: TeamMembersDisplay

    var body: some View {
        Section("Team members") {
            switch display.state {
            case .unavailable:
                Text("The team roster is not available. Nothing here means an empty team.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-team-members-unavailable")
            case .members(let stale):
                if stale {
                    Text("This roster comes from an expired sync.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if display.rows.isEmpty {
                    Text("The roster is empty.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(display.rows, id: \.login) { row in
                        HStack {
                            Text(row.title)
                            if row.title != row.login {
                                Text(row.login)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(row.slaHours.map { "\($0)h SLA" } ?? "— SLA")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(row.slaHours == nil ? .secondary : .primary)
                        }
                    }
                }
            }
            ForEach(display.notes, id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Settings · reading the active profile's roster
//
// The page shows committed state, so it asks the resolver the "no fetch ran" question: the cached
// roster's own freshness decides whether it is stale. A live pass's outcome belongs to the refresh
// path that actually fetched (it passes its own `syncOutcome` to the Team Ops aggregator); deriving
// one here would claim a sync this page never saw.
//
// A recorded failure is the one thing taken from the file, and it comes through the same derivation
// the socket and the Workspace use: `.failed` degrades the roster to the hand-written list (E8),
// while a recorded success is reported as "no fetch" so the cache's timestamp decides freshness.

@MainActor
final class SettingsTeamMembersModel: ObservableObject {
    /// The active profile's name; nil when the document has no active profile at all.
    @Published private(set) var profileName: String?
    /// The active profile's roster; nil when the profile has no team context to resolve one from.
    @Published private(set) var display: TeamMembersDisplay?
    /// Why the document could not be read cleanly, when it could not.
    @Published private(set) var problem: String?

    private let store: ProfileStore
    private let now: () -> Date

    init(
        store: ProfileStore? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store ?? Self.defaultStore()
        self.now = now
        reload()
    }

    /// A UI test can point this at a temporary directory so the page never reads the human's
    /// `profiles.json`. The shipped build always uses the default location.
    private static func defaultStore() -> ProfileStore {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["GHPR_PROFILES_DIR"], !path.isEmpty {
            return ProfileStore(directory: URL(fileURLWithPath: path, isDirectory: true))
        }
        #endif
        return ProfileStore()
    }

    func reload() {
        let snapshot = store.snapshot()
        problem = snapshot.diagnostics.map(\.message).first ?? snapshot.problem.map { String(describing: $0) }
        guard let active = snapshot.document.profile(id: snapshot.activeProfileID) else {
            profileName = nil
            display = nil
            return
        }
        profileName = active.name
        guard let context = active.teamContext else {
            display = nil
            return
        }
        let cache = context.githubTeam
        display = TeamMembersDisplay(resolveTeamMembers(
            context,
            sync: TeamSyncOutcome.derive(lastFailure: cache?.lastFailure, lastSyncedAt: cache?.lastSyncedAt),
            now: now()
        ))
    }
}

struct TeamMembersSettingsPage: View {
    @ObservedObject var model: SettingsTeamMembersModel

    var body: some View {
        if let profileName = model.profileName {
            Section("Profile") {
                LabeledContent("Members are resolved for", value: profileName)
                    .accessibilityIdentifier("settings-team-members-profile")
                if let problem = model.problem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if let display = model.display {
                TeamMembersSettingsSection(display: display)
            } else {
                Section("Team members") {
                    Text("This profile has no team roster configured.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-team-members-none")
                }
            }
        } else {
            Section("Team members") {
                Text("No profile is active, so there is no roster to show.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-team-members-no-profile")
            }
        }
    }
}

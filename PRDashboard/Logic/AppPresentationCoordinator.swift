import Foundation

/// What a window or the menu bar asks Settings to show for the active profile.
enum ProfileSettingsIntent: Equatable, Sendable {
    case manageProfiles
    case editTeam
    case editViews
    case applyRecommendedViews
}

/// The sections of one profile in the consolidated Profiles settings page.
enum ProfileSettingsSection: Equatable, Hashable, Sendable {
    case basicAndTeam
    case viewsAndMenuBar
    case advanced
}

/// A resolved request: the profile is the one active when the person clicked, never one that
/// happened to become active while Settings was opening.
struct ProfileSettingsRoute: Equatable, Sendable {
    let intent: ProfileSettingsIntent
    /// The profile that was active when the action was taken. Nil when the document's
    /// active id names no profile: Manage Profiles can still open the management page so the
    /// person sees the diagnostic and chooses one, while the profile-specific intents have no
    /// target and must never fall back to another profile.
    let profileID: String?
    let section: ProfileSettingsSection
    let recommendedPreset: RecommendedViews.Preset?

    var hasTargetProfile: Bool { profileID != nil }

    var legacyTab: SettingsTab {
        switch intent {
        case .editTeam:
            return .team
        case .manageProfiles, .editViews, .applyRecommendedViews:
            return section.legacyTab
        }
    }

    var settingsTab: SettingsTab { .profiles }

    var workspaceSection: ProfileSettingsSection {
        switch intent {
        case .manageProfiles, .editTeam:
            return .basicAndTeam
        case .editViews, .applyRecommendedViews:
            return .viewsAndMenuBar
        }
    }
}

struct ProfileSettingsRouteRequest: Equatable, Sendable {
    let route: ProfileSettingsRoute
    let serial: Int
}

enum ProfileSettingsRouting {
    /// Resolves an intent from one document snapshot. A dangling active id keeps the route
    /// deliberately target-less: Manage Profiles still opens the management page, while the
    /// profile-specific intents surface a visible unavailable state instead of picking another
    /// profile.
    static func resolve(
        _ intent: ProfileSettingsIntent,
        in document: ProfilesDocument
    ) -> ProfileSettingsRoute {
        let profile = document.profile(id: document.activeProfileID)
        let profileID = profile?.id
        switch intent {
        case .manageProfiles, .editTeam:
            return ProfileSettingsRoute(
                intent: intent,
                profileID: profileID,
                section: .basicAndTeam,
                recommendedPreset: nil
            )
        case .editViews:
            return ProfileSettingsRoute(
                intent: intent,
                profileID: profileID,
                section: .viewsAndMenuBar,
                recommendedPreset: nil
            )
        case .applyRecommendedViews:
            return ProfileSettingsRoute(
                intent: intent,
                profileID: profileID,
                section: .viewsAndMenuBar,
                recommendedPreset: profile.map { RecommendedViews.Context(kind: $0.kind).preset }
            )
        }
    }

    /// Shown when a profile-specific entry is asked to open a target while the document's active
    /// id names no profile, so the attempt ends visibly instead of doing nothing.
    static let targetUnavailableMessage =
        "The active profile named in profiles.json no longer exists, so that profile section could not be opened. Open Manage Profiles to choose an active profile."

    /// Shown when the profile captured at click time disappears before the route can land. Unlike
    /// the dangling-active case, the document's active id may have become valid in the meantime.
    static let requestedProfileUnavailableMessage =
        "The requested profile is no longer available, so that profile section could not be opened. The active profile may have changed since you clicked; open Manage Profiles to choose a profile."

    static func unavailableMessage(for route: ProfileSettingsRoute) -> String {
        route.profileID == nil ? targetUnavailableMessage : requestedProfileUnavailableMessage
    }

    static func legacyTab(for section: ProfileSettingsSection) -> SettingsTab {
        section.legacyTab
    }
}

enum AppPresentation: Identifiable {
    case settings(SettingsTab)
    case profileSettings(ProfileSettingsIntent)
    case jiraSetup(JiraSetupContext)
    /// A Saved Views workspace window, opened on one view.
    case workspace(String)

    var id: UUID {
        switch self {
        case .settings(_), .profileSettings(_):
            return UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        case .jiraSetup(let context):
            return context.id
        case .workspace(_):
            // There is one workspace window; opening another view retargets it rather than stacking
            // windows, so the identity is constant.
            return UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        }
    }
}

@MainActor
final class AppPresentationCoordinator {
    typealias PresentationHandler = (AppPresentation) -> Void

    private let presentationHandler: PresentationHandler

    init(presentationHandler: @escaping PresentationHandler) {
        self.presentationHandler = presentationHandler
    }

    func present(_ presentation: AppPresentation) {
        presentationHandler(presentation)
    }
}

import Foundation

enum AppPresentation: Identifiable {
    case settings(SettingsTab)
    case jiraSetup(JiraSetupContext)
    /// A Saved Views workspace window, opened on one view.
    case workspace(String)

    var id: UUID {
        switch self {
        case .settings(_):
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

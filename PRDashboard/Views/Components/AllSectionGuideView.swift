import SwiftUI

/// The only-`All` guide, shared by the menu bar panel and the Workspace window.
///
/// The view draws what `AllGuidePresentation` says and hands the chosen action back; which window
/// that opens, and that the recommended preset only touches a draft until Save, belong to the host.
struct AllSectionGuideView: View {
    let presentation: AllGuidePresentation
    let perform: (AllGuideAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(presentation.title)
                .font(.system(size: 12, weight: .medium))
            Text(presentation.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                ForEach(presentation.actions, id: \.self) { action in
                    Button(action.title) { perform(action) }
                        .help(action.help)
                        .accessibilityIdentifier(action.accessibilityIdentifier)
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        // `children: .contain` first, or the identifier would turn the block into one element and
        // every button would lose its own id (the mistake the saved views bar documents).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("all-guide")
    }
}

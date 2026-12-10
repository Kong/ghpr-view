import AppKit
import SwiftUI

// MARK: - Saved Views E · the workspace window
//
// Native three columns: views on the left, the selected view's rows in the middle, and the row the
// user opened on the right. Every value here comes from `SavedViewWorkspaceModel`, which in turn
// takes them from the adapter: this file lays them out and judges nothing. In particular it never
// decides whether a list is empty — `columns` is nil only when the round has no answer for the view,
// and that case says so rather than drawing an empty list.

struct SavedViewWorkspaceView: View {
    @ObservedObject var model: SavedViewWorkspaceModel
    @State private var viewID: String?

    /// Open the window on one view; `nil` starts with nothing selected.
    init(model: SavedViewWorkspaceModel, initialViewID: String? = nil) {
        self.model = model
        _viewID = State(initialValue: initialViewID)
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 180, idealWidth: 220, maxWidth: 320)
            rowsColumn
                .frame(minWidth: 320, idealWidth: 520)
            detailColumn
                .frame(minWidth: 260, idealWidth: 360, maxWidth: 560)
        }
        .frame(minWidth: 820, minHeight: 460)
        // No identifiers of my own here. Two were added for a UI case and both turned out to be absent
        // from the accessibility tree — an identifier on `HSplitView` and one on a zero-size,
        // transparent `Text` — so a case asserting them could never pass for the right reason. The
        // window carries its own identifier and the sidebar already exposes which row is selected.
        .onAppear { if viewID == nil { viewID = model.switcherItems().first?.viewID } }
    }

    // MARK: - Left

    private var sidebar: some View {
        List(selection: $viewID) {
            ForEach(model.switcherItems(), id: \.viewID) { item in
                HStack(spacing: 6) {
                    Text(item.name)
                        .lineLimit(1)
                    if item.hasFilter {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(item.viewID)
            }
        }
    }

    // MARK: - Middle

    private var rowsColumn: some View {
        Group {
            if let columns = columns {
                List {
                    ForEach(columns.rows, id: \.ref) { row in
                        rowView(row)
                    }
                }
            } else {
                noAnswer
            }
        }
    }

    private func rowView(_ row: SavedViewRow) -> some View {
        let open = { model.open(row.ref, in: currentViewID) }
        return Group {
            if let pr = model.matchedPR(for: row) {
                PRRowView(pr: pr, onOpen: open, onOpenJira: { _ in }, onCopyURL: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.url.absoluteString, forType: .string)
                }, isPinned: row.isPinned, showJiraTicket: false,
                savedViewBlockers: row.blockers)
            } else {
                ExternalSavedPRRow(row: row, onOpen: open)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace-row-\(row.ref.identifier)")
    }

    // MARK: - Right

    private var detailColumn: some View {
        Group {
            if let detail = columns?.detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(detail.title)
                            .font(.headline)
                        Text(detail.url.absoluteString)
                            .font(.caption)
                            .textSelection(.enabled)
                        if detail.blockers.isEmpty {
                            Text("No blockers")
                                .font(.caption)
                        } else {
                            ForEach(Array(detail.blockers.enumerated()), id: \.offset) { _, blocker in
                                Text(blocker.kind)
                                    .font(.caption)
                            }
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Select a pull request")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var noAnswer: some View {
        Text("This view has not been read yet.")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentViewID: String {
        viewID ?? model.switcherItems().first?.viewID ?? ""
    }

    private var columns: SavedViewWorkspaceColumns? {
        model.columns(for: currentViewID)
    }
}

import AppKit
import SwiftUI

/// Width used for a badge's glass chip until SwiftUI has reported the real badge frame.
private let categoryBadgeFallbackWidth: CGFloat = 28
private let categorySelectorSpace = "panel-category-selector-space"

private struct CategoryBadgeRectKey: PreferenceKey {
    static let defaultValue: [PRPanelCategory: CGRect] = [:]
    static func reduce(value: inout [PRPanelCategory: CGRect], nextValue: () -> [PRPanelCategory: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}
/// Horizontal padding inside the count badge. It keeps the digit a comfortable hit target,
/// so it is also the slack that has to be compensated when centring the title + badge cluster.
private let categoryBadgePadding: CGFloat = 6
/// Tighter padding while the badge's filter is active: the glyph joins the count, and the
/// cell has to keep an even margin around the wider cluster.
private let categoryBadgeActivePadding: CGFloat = 4
/// Tightest padding for a three-character count ("99+"), the widest the badge can get.
private let categoryBadgeWidePadding: CGFloat = 2
/// The count is secondary information, so a three-character count shrinks the digits instead of
/// pulling the title another size step down.
private let categoryBadgeWideFontSize: CGFloat = 9

/// A count of three characters is the widest the badge can get, so anything above 99 is capped
/// there. Kept out of the view so the cap can be tested without a screenshot.
func badgeCountText(_ count: Int) -> String {
    count > 99 ? "99+" : count.formatted()
}

struct PRPanelView: View {
    let snapshot: PRPanelSnapshot
    let actions: PRPanelActions
    @Binding var searchText: String
    @ObservedObject var interaction: PanelInteractionCoordinator
    var onboardingManager: OnboardingManager? = nil
    /// Saved Views in the menu bar entry, from the new `views.json` runtime. Nil until the app
    /// wires it: the panel then draws exactly what it drew before this file existed.
    ///
    /// Deliberately **not** named `savedViews`: `snapshot.savedViews` is a different, older feature
    /// (UUID ids, facet selections, `UserDefaults`), also drawn by this panel in `FacetFilterPanel`.
    var savedViewsContext: PRPanelSavedViewsContext? = nil
    var searchFocusRequest: UInt64 = 0
    var onSearchCompositionChanged: (Bool) -> Void = { _ in }
    var onSearchEscape: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.panelReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var categoryNamespace
    @State private var hoveredCategory: PRPanelCategory?
    @State private var pressedCategory: PRPanelCategory?
    @State private var showSyncDetails = false
    @State private var showSubscription = false
    @State private var followError: String?
    @State private var pendingFollows: Set<String> = []
    @StateObject private var tooltipPresenter = HoverTooltipPresenter()
    @State private var firstVisibleApprovalPRID: Int?
    @State private var firstVisibleReviewStatusPRID: Int?
    @State private var showSaveViewSheet = false
    @State private var savedViewName = ""
    @State private var refreshRotation: Double = 0
    @State private var refreshFeedbackIsActive = false
    @State private var refreshFeedbackTask: Task<Void, Never>?
    // AppKit/SwiftUI focus binding mirrors the coordinator's authoritative target.
    @FocusState private var nativeControlFocus: PanelFocusTarget?

    private var layoutSnapshot: PRPanelSnapshot { interaction.displayedSnapshot ?? snapshot }
    private var layoutProjection: PRPanelProjection { interaction.displayedStructure ?? layoutSnapshot.projection }
    /// The category this panel actually honours: the old one only where the old filters still exist.
    private var selectedCategory: PRPanelCategory {
        SavedViewsPanelInput.category(interaction.selectedCategory, usesLegacyFilters: showsLegacyFilters)
    }
    @State private var badgeRects: [PRPanelCategory: CGRect] = [:]

    /// An active badge filter adds a glyph to the count, and a three-character count is wider
    /// again, so the title steps down and the badge tightens to keep the cell margin even. The
    /// widest count shrinks the digits themselves rather than the title, which keeps the label at
    /// its two sizes.
    private func badgeMetrics(for badge: PRPanelCategory) -> (titleSize: CGFloat, padding: CGFloat, countSize: CGFloat) {
        guard selectedCategory == badge else { return (11, categoryBadgePadding, 11) }
        let count = badge == .myUnread ? layoutProjection.authoredUnreadThreadCount : layoutProjection.reviewAttentionCount
        return count > 99 ? (10, categoryBadgeWidePadding, categoryBadgeWideFontSize) : (10, categoryBadgeActivePadding, 11)
    }

    private var searchSuggestions: [PRSearchScope.Suggestion] {
        PRSearchScope.suggestions(for: interaction.displayedSearchText)
    }
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    private var isRefreshing: Bool { snapshot.prList.isLoading }

    var body: some View {
        #if GHPR_PROFILE
        let profile = PerformanceProfile.begin("PanelBody")
        defer { PerformanceProfile.end(profile) }
        #endif
        // Disclosure follows the committed coordinator value, so the transition
        // matches the commit rather than the button press.
        return AnimatedPanelLayout(
            facetHeight: interaction.displayedFacetPanel ? PanelMetrics.facetPanelHeight : 0,
            maximumHeight: interaction.maximumContentHeight,
            interaction: interaction,
            content: panelContent
        )
        .animation(PanelMotion.facetDisclosure(reduceMotion: reduceMotion), value: interaction.displayedFacetPanel)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay {
            if contrast == .increased {
                Rectangle().stroke(Color.primary, lineWidth: 1).allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: HoverTooltipCoordinateSpace.name)
        .coordinateSpace(name: "panel-layout")
        .onPreferenceChange(PanelGeometryPreferenceKey.self) { interaction.recordGeometrySamples($0) }
        .environment(\.hoverTooltipPresenter, tooltipPresenter)
        .environment(\.panelGeometryInteraction, interaction)
        .overlay(alignment: .topLeading) {
            HoverTooltipOverlay(presenter: tooltipPresenter)
        }
        .overlay(alignment: .bottom) {
            if let actionError = layoutSnapshot.actionError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(actionError).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(action: actions.dismissActionError) { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss action error")
                }
                .font(.system(size: PanelMetrics.metadataSize))
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(Rectangle().stroke(Color.secondary, lineWidth: 1))
                .padding(.horizontal, PanelMetrics.inset)
                .padding(.bottom, PanelMetrics.footerHeight + 4)
            }
        }
        .onAppear {
            configureInteraction()
            interaction.updateSearchText(searchText)
            interaction.receive(snapshot: snapshot, reason: .userIntent)
            syncOnboardingState()
        }
        .onChange(of: snapshot.presentationRevision) { _ in interaction.receive(snapshot: snapshot) }
        .onChange(of: searchText) { interaction.updateSearchText($0) }
        .onChange(of: interaction.focusTarget) { target in
            switch target {
            case .section, .refresh: nativeControlFocus = target
            case .row:
                nativeControlFocus = nil
                DispatchQueue.main.async {
                    if interaction.isPresented { interaction.restoreRowFocus() }
                }
            case nil: nativeControlFocus = nil
            }
        }
        .onChange(of: interaction.isPresented) { presented in
            if !presented {
                tooltipPresenter.dismissAll()
                hoveredCategory = nil
                pressedCategory = nil
                showSyncDetails = false
                showSubscription = false
                resetRefreshFeedback()
            }
        }
        .onChange(of: interaction.isWindowActive) { active in
            if !active { tooltipPresenter.dismissAll() }
        }
        .onDisappear {
            tooltipPresenter.dismissAll()
            resetRefreshFeedback()
        }
        .onReceive(NotificationCenter.default.publisher(for: .panelFocusedDetailsDidClose)) { note in
            interaction.restoreRowFocus(origin: note.userInfo?["originRowID"] as? PRPanelRowID, in: note.object as? NSWindow)
        }
        .onChange(of: onboardingAvailableSteps) { _ in
            syncOnboardingState()
        }
        .onPreferenceChange(FirstApprovalBadgeIDPreferenceKey.self) { firstVisibleApprovalPRID = $0 }
        .sheet(isPresented: $showSaveViewSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Save Current Filters").font(.headline)
                TextField("View name", text: $savedViewName)
                HStack {
                    Spacer()
                    Button("Cancel") {
                        savedViewName = ""
                        showSaveViewSheet = false
                    }
                    Button("Save") {
                        guard actions.saveCurrentView(savedViewName) != nil else { return }
                        savedViewName = ""
                        showSaveViewSheet = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(savedViewName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 280)
        }
        .onPreferenceChange(FirstReviewStatusBadgeIDPreferenceKey.self) { firstVisibleReviewStatusPRID = $0 }
    }

    private var nativeSavedViewsContext: PRPanelSavedViewsContext? {
        guard var context = savedViewsContext else { return nil }
        context.nativeRow = { row, pr, togglePin in
            AnyView(makeRow(nil, pr: pr, savedView: row, onSavedPin: togglePin))
        }
        return context
    }

    private func panelContent(facetHeight: CGFloat) -> some View {
        let snapshot = layoutSnapshot
        return VStack(spacing: 0) {
            headerView
            facetSection(facetHeight: showsLegacyFilters ? facetHeight : 0)
            Divider()

            if let savedViewsContext = nativeSavedViewsContext {
                // The Saved Views area observes the controller itself, so a selection change
                // re-renders here without this view holding a second copy of the selection.
                PRPanelSavedViewsArea(
                    context: savedViewsContext,
                    fallback: AnyView(listBody(snapshot)),
                    query: searchText,
                    selections: snapshot.activeFacetSelections
                )
            } else {
                listBody(snapshot)
            }

            Divider()
            footerView
        }
    }

    /// The panel's ordinary body: whatever it drew before Saved Views existed.
    @ViewBuilder
    private func listBody(_ snapshot: PRPanelSnapshot) -> some View {
        if selectedCategory == .mentions {
            prListView
        } else if snapshot.prList.isLoading && !snapshot.prList.hasUsableData {
            loadingView
        } else if !snapshot.prList.hasUsableData, let error = snapshot.prList.error {
            errorView(error)
        } else if !snapshot.prList.hasUsableData && selectedCategory == selectedCategory.tab {
            emptyView
        } else {
            prListView
        }
    }

    /// The filter section keeps its intrinsic height and is revealed by the
    /// interpolated container, which is what pushes the list down.
    private func facetSection(facetHeight: CGFloat) -> some View {
        let snapshot = layoutSnapshot
        let progress = min(max(facetHeight / PanelMetrics.facetPanelHeight, 0), 1)
        return VStack(spacing: 0) {
            if facetHeight > 0 {
                FacetFilterPanel(
                    facetOptions: snapshot.facetOptions,
                    activeFacetSelections: snapshot.activeFacetSelections,
                    savedViews: snapshot.savedViews,
                    actions: actions
                ) { showSaveViewSheet = true }
            }
        }
        .frame(height: facetHeight, alignment: .top)
        .clipped()
        .opacity(Double(progress))
        .offset(y: -6 * (1 - progress))
        .allowsHitTesting(interaction.displayedFacetPanel)
        .accessibilityHidden(!interaction.displayedFacetPanel)
    }

    // MARK: - Header

    private var headerView: some View {
        let snapshot = layoutSnapshot
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PanelSearchField(
                    text: Binding(get: { searchText }, set: updateQuery),
                    focusRequest: searchFocusRequest &+ interaction.searchFocusRequest,
                    onCompositionChanged: { composing in
                        interaction.setInteraction(.composition, active: composing)
                        onSearchCompositionChanged(composing)
                    },
                    onEscape: { if let onSearchEscape { onSearchEscape() } else { interaction.escape() } }
                )
                .frame(maxWidth: .infinity)
                .frame(height: PanelMetrics.toolSize)

                if showsLegacyFilters {
                Button {
                    interaction.toggleFacetPanel()
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: PanelMetrics.symbolSize))
                        .frame(minWidth: PanelMetrics.toolSize, minHeight: PanelMetrics.toolSize)
                }
                .foregroundStyle(interaction.displayedFacetPanel ? Color.accentColor : Color.primary)
                .panelToolButton()
                .help(interaction.displayedFacetPanel ? "Close Filters" : "Filter")
                .accessibilityLabel("Filter")
                .accessibilityValue(interaction.displayedFacetPanel ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("panel-filter")
                .panelOnboardingAnchor(onboardingManager, step: .filter)
                }

                if let controller = savedViewsContext?.controller {
                    Button {
                        // The same selection a pinned Mentions slot makes: the body is decided by the
                        // controller, so a category flag could leave the previous view on screen.
                        controller.select(BuiltinViews.mentionsID, on: .menuBar)
                    } label: {
                        Image(systemName: "tray")
                            .font(.system(size: PanelMetrics.symbolSize))
                            .frame(minWidth: PanelMetrics.toolSize, minHeight: PanelMetrics.toolSize)
                    }
                    .panelToolButton()
                    .help("Inbox")
                    .accessibilityLabel("Inbox")
                    .accessibilityIdentifier("panel-saved-view-inbox")
                }

                Button(action: triggerRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: PanelMetrics.symbolSize))
                        .rotationEffect(.degrees(refreshRotation))
                        .frame(minWidth: PanelMetrics.toolSize, minHeight: PanelMetrics.toolSize)
                }
                .foregroundStyle(isRefreshing || refreshFeedbackIsActive ? Color.accentColor : Color.primary)
                .panelToolButton()
                .keyboardShortcut("r", modifiers: .command)
                .disabled(isRefreshing)
                .help("Refresh")
                .accessibilityLabel("Refresh")
                .accessibilityValue(isRefreshing ? "Refreshing" : "Ready")
                .accessibilityIdentifier("panel-refresh")
                .focused($nativeControlFocus, equals: .refresh)
            }
            .frame(minHeight: PanelMetrics.toolbarHeight)
            // One bar, not two: the shared rail draws the selection when Saved Views is wired, so
            // the old category row would be a second appearance for the same choice. It stays for
            // the unwired panel, where the rail is not there to replace it.
            if savedViewsContext == nil {
                categorySelector
                    .padding(.horizontal, 2)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
            }

            if !searchSuggestions.isEmpty || !snapshot.labelSuggestions.isEmpty || !snapshot.facetChips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(searchSuggestions) { suggestion in
                            Button { updateQuery(suggestion.query) } label: {
                                Label(suggestion.title, systemImage: suggestion.systemImage)
                            }
                            .buttonStyle(.borderless)
                            .help("Filter by \(suggestion.query)")
                        }
                        ForEach(snapshot.labelSuggestions) { option in
                            Button { actions.selectLabelSuggestion(option) } label: {
                                Label("\(option.displayName) · \(option.field.providerTitle) · \(option.count)", systemImage: option.field.symbolName)
                            }
                            .buttonStyle(.borderless)
                            .help("Filter by \(option.field.providerTitle) label \(option.displayName)")
                        }
                        ForEach(snapshot.facetChips) { chip in
                            Button { actions.toggleFacet(chip.field, chip.key) } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: chip.field.symbolName)
                                    Text(chip.displayName)
                                    Image(systemName: "xmark")
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(chip.displayName) filter")
                        }
                    }
                    .font(.system(size: PanelMetrics.metadataSize))
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.bottom, 8)
            }
            if let message = PRSearchScope.validationMessage(for: interaction.displayedSearchText) {
                Text(message)
                    .font(.system(size: PanelMetrics.metadataSize))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("panel-query-diagnostic")
                    .padding(.bottom, 6)
                    .opacity(interaction.isComposing ? 0 : 1)
                    .accessibilityHidden(interaction.isComposing)
            }
        }
        .padding(.horizontal, PanelMetrics.inset)
    }
    @ViewBuilder
    private var categorySelector: some View {
        if #available(macOS 26.0, *), !reduceTransparency {
            categoryButtons.background {
                PanelCategoryGlassMaterial(
                    selected: interaction.selectedCategory, hovered: hoveredCategory, pressed: pressedCategory,
                    reduceMotion: reduceMotion, increasedContrast: contrast == .increased,
                    badgeRects: badgeRects
                )
                .allowsHitTesting(false)
            }
        } else {
            categoryButtons
                .animation(PanelMotion.filter(reduceMotion: reduceMotion), value: interaction.selectedCategory)
                .animation(PanelMotion.filter(reduceMotion: reduceMotion), value: hoveredCategory)
                .animation(PanelMotion.feedback(reduceMotion: reduceMotion), value: pressedCategory)
        }
    }

    private var categoryButtons: some View {
        HStack(spacing: 2) {
            ForEach(PRPanelCategory.tabs) { category in
                let metrics = category.badge.map { badgeMetrics(for: $0) }
                // Center the whole "title + badge" cluster inside the cell with equal left/right
                // margins. A fixed-width badge slice used to shove the title off-centre; hugging
                // the group and centring it keeps both margins equal, and both buttons stay
                // independently tappable. Cells without a badge let the title fill the cell so the
                // tap target stays the whole segment.
                Group {
                    if let badge = category.badge {
                        HStack(spacing: 4) {
                            categoryButton(category)
                            categoryButton(badge)
                                .fixedSize()
                                .help(badgeHelp(badge))
                                // The glass chip has to cover the badge exactly, and the badge
                                // changes width when its filter glyph appears, so report the real
                                // frame instead of assuming a fixed slice.
                                .background {
                                    GeometryReader { proxy in
                                        Color.clear.preference(
                                            key: CategoryBadgeRectKey.self,
                                            value: [badge: proxy.frame(in: .named(categorySelectorSpace))]
                                        )
                                    }
                                }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        // The badge carries its own horizontal padding, so centring the cluster
                        // leaves a visibly wider gap on the right than on the left. Shift by half
                        // of that padding so the visible ink, not the padded frame, is centred.
                        .offset(x: (metrics?.padding ?? categoryBadgePadding) / 2)
                    } else {
                        categoryButton(category)
                    }
                }
                .frame(maxWidth: .infinity)
                .background {
                    if category.badge != nil {
                        // Centring the cluster leaves blank space at both ends of the segment, and
                        // that space has to keep working: it selects the primary category, which
                        // also clears an active badge filter. A background fills whatever size the
                        // content asks for instead of imposing one, so the row keeps its height.
                        Button { interaction.selectCategory(category) } label: {
                            Color.clear.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    }
                }
                // The cell itself has no label, so tests need the real rectangle rather than a
                // width recomputed from the selector frame and the gap constant.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("panel-category-cell-\(category.rawValue)")
                .background {
                    if #available(macOS 26.0, *), !reduceTransparency {
                        Color.clear
                    } else if selectedCategory.tab == category {
                        Capsule()
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .overlay(Capsule().strokeBorder(
                                contrast == .increased ? Color.primary : Color.secondary.opacity(0.35),
                                lineWidth: contrast == .increased ? 1 : 0.75
                            ))
                            .matchedGeometryEffect(id: "panel-category-selection", in: categoryNamespace)
                    } else if hoveredCategory?.tab == category {
                        Capsule().fill(Color.primary.opacity(0.06))
                    }
                }
            }
        }
        .coordinateSpace(name: categorySelectorSpace)
        .onPreferenceChange(CategoryBadgeRectKey.self) { badgeRects = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("panel-category-selector")
    }

    private func categoryButton(_ category: PRPanelCategory) -> some View {
        let selected = interaction.selectedCategory == category
        return Button {
            interaction.selectCategory(selected ? category.tab : category)
        } label: {
            categoryLabel(category, selected: selected)
        }
        .buttonStyle(PanelCategoryButtonStyle(category: category, pressedCategory: $pressedCategory))
        .onHover { hovering in
            if hovering {
                hoveredCategory = category
            } else if hoveredCategory == category {
                hoveredCategory = nil
            }
        }
        .accessibilityLabel(category.title)
        .accessibilityValue(categoryValue(category, selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("panel-category-\(category.rawValue)")
    }

    private func categoryValue(_ category: PRPanelCategory, selected: Bool) -> Text {
        switch category {
        case .myUnread: return Text("\(layoutProjection.authoredUnreadThreadCount) unread review threads")
        case .reviewAttention: return Text("PRs needing my review: \(layoutProjection.reviewAttentionCount)")
        default: return Text(selected ? "Selected" : "")
        }
    }

    private func badgeHelp(_ badge: PRPanelCategory) -> Text {
        let selected = selectedCategory == badge
        if badge == .myUnread {
            return selected ? Text("Show all my PRs") : Text("Show PRs with unread comments")
        }
        return selected ? Text("Show all review PRs") : Text("Show PRs needing my review")
    }

    @ViewBuilder
    private func categoryLabel(_ category: PRPanelCategory, selected: Bool) -> some View {
        let isBadge = category != category.tab
        // While a badge filter is active its glyph joins the title, so the title steps down to
        // keep the whole cluster inside the cell with an even margin.
        let metrics = category.badge.map { badgeMetrics(for: $0) }
        let label = Group {
            if isBadge {
                let isUnread = category == .myUnread
                let count = isUnread ? layoutProjection.authoredUnreadThreadCount : layoutProjection.reviewAttentionCount
                // The little glyph marks the badge as the active filter, so it only appears
                // once the badge itself has been clicked.
                let isActiveFilter = selectedCategory == category
                HStack(spacing: 2) {
                    if isActiveFilter {
                        Image(systemName: isUnread ? "bubble.left.fill" : "checklist")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    Text(badgeCountText(count))
                        .monospacedDigit()
                }
                .padding(.horizontal, badgeMetrics(for: category).padding)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .font(.system(size: badgeMetrics(for: category).countSize, weight: .semibold))
                .foregroundStyle(badgeColor(count: count, tint: isUnread ? .orange : .blue))
            } else {
                Text(category.title)
                    .font(.system(size: metrics?.titleSize ?? 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? HierarchicalShapeStyle.primary : .secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 28)
        .contentShape(Capsule())
        if #available(macOS 26.0, *), !reduceTransparency {
            label.background {
                if isBadge && selected {
                    Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.2 : 0.08)).padding(2)
                }
            }
        } else {
            label.background {
                if isBadge && (selected || hoveredCategory == category) {
                    Capsule()
                        .fill(Color.primary.opacity(selected ? 0.12 : 0.06))
                        .padding(2)
                        .scaleEffect(pressedCategory == category ? 0.96 : 1)
                }
            }
        }
    }

    private func badgeColor(count: Int, tint: Color) -> Color {
        guard count > 0 else { return .secondary }
        return contrast == .increased ? .primary : tint
    }

    private var prListView: some View {
        let snapshot = layoutSnapshot
        let summary = interaction.latestSnapshot?.projection ?? snapshot.projection
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if selectedCategory == .mentions { followedSection }
                    if let followError {
                        Label(followError, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(8)
                    }
                    if let error = snapshot.prList.error { staleDataBanner(error).panelGeometry(.error) }
                    if selectedCategory == .all {
                        PRSummaryView(
                            readyToMerge: summary.summaryReadyToMerge,
                            changesRequested: summary.summaryChangesRequested,
                            ciFailing: summary.summaryCIFailing,
                            ciRunning: summary.summaryCIRunning,
                            toReview: summary.summaryWaitingForMyReview
                        )
                        // Reserve the legacy scroller gutter even when the list fits, so summary wrapping stays stable.
                        .frame(width: PanelMetrics.width - 16 - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy), alignment: .leading)
                        .frame(height: interaction.protectsLayout ? interaction.protectedGeometry[.summary]?.height : nil, alignment: .top)
                        .clipped()
                        .panelGeometry(.summary)
                    }
                    if (selectedCategory != .mentions || self.snapshot.followedPRs.isEmpty),
                       selectedCategory.sections.allSatisfy({ displayedRowIDs(for: $0).isEmpty }) {
                        noMatchingPRs
                    }
                    ForEach(selectedCategory.sections, id: \.self) { section in
                        sectionBlock(section, count: displayedRowIDs(for: section).count,
                                     onboardingStep: onboardingStep(for: section))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(PanelScrollViewBinding(interaction: interaction))
            }
            // NOTE: intentionally no `.animation(..., value: selectedCategory)` on this
            // subtree. That modifier animates every animatable change the category swap
            // causes — including scroll offset and row positions — which is what made the
            // list appear to move up and then down. A visible transition must be done
            // without moving layout (cross-fade); until then stability beats animation.
            .panelGeometry(.list)
            .accessibilityIdentifier("panel-pr-list")
            .onHover { interaction.setPointerInsideList($0) }
            .onChange(of: interaction.commitRevision) { _ in
                DispatchQueue.main.async {
                    // Unchanged geometry produces no preference notification. Complete
                    // its zero-displacement restoration after this layout turn as well.
                    interaction.recordGeometry(interaction.geometry)
                }
            }
            .onPreferenceChange(PanelGeometryPreferenceKey.self) { frames in
                guard !interaction.protectsLayout, let target = interaction.pendingAnchorRestoration else { return }
                let key: PanelGeometryID
                switch target {
                case let .row(id): key = .row(id)
                case let .section(id): key = .section(id)
                case .refresh: return
                }
                // Realized anchors are corrected by exact clip-view displacement. A lazy
                // offscreen anchor needs materializing first, then the same correction.
                if frames[key] == nil { reader.scrollTo(target) }
            }
            .onAppear { interaction.currentListVersion = snapshot.prList.lastUpdated }
            .onChange(of: snapshot.prList.lastUpdated) { version in
                interaction.currentListVersion = version
            }
            .onChange(of: interaction.selectedCategory) { category in
                let offset = interaction.restorableScrollOffset(for: category,
                                                               listVersion: snapshot.prList.lastUpdated)
                interaction.requestScrollRestore(offset ?? .zero, for: category,
                                                 listVersion: snapshot.prList.lastUpdated)
            }
            .onChange(of: interaction.keyboardRevealRevision) { _ in
                guard !interaction.protectsLayout, let target = interaction.keyboardRevealTarget else { return }
                // A row that already sits fully on screen must not be re-aligned; otherwise every
                // keystroke jitters the list even when nothing needs to move.
                if case let .row(id) = target, interaction.isVisible(id) { return }
                // Keyboard movement should read as continuous scrolling, not a jump: animate the
                // reveal with the shared motion token and fall back to an instant move only when
                // reduceMotion is on. Disabling animation outright is what made it snap.
                withAnimation(PanelMotion.filter(reduceMotion: reduceMotion)) {
                    reader.scrollTo(target)
                }
            }
        }
    }


    /// Whether the panel still offers the pre-Saved-Views filters at all.
    ///
    /// With Saved Views wired, the funnel and the old category switches are not in this panel: their
    /// stored configuration stays on disk, but nothing here reads or applies it, so no old selection
    /// can quietly narrow what `All` shows.
    private var showsLegacyFilters: Bool { savedViewsContext == nil }


    private var noMatchingPRs: some View {
        VStack(spacing: 8) {
            Text(noMatchingPRsTitle).font(.headline)
            if showsLegacyFilters, selectedCategory == .myUnread {
                Button("Show all my PRs") { interaction.selectCategory(.myPRs) }
            } else if showsLegacyFilters, selectedCategory == .reviewAttention {
                Button("Show all review PRs") { interaction.selectCategory(.reviews) }
            } else if showsLegacyFilters, selectedCategory != .all {
                Button("Show all categories") { interaction.selectCategory(.all) }
            }
            if !searchText.isEmpty { Button("Clear query") { updateQuery("") } }
            // No funnel on this path, so no facet bar to clear from: offering the button would
            // imply a filter the panel is not applying.
            if showsLegacyFilters, !snapshot.activeFacetSelections.isEmpty {
                Button("Clear filters", action: actions.clearAllFacets)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
    }

    private var noMatchingPRsTitle: LocalizedStringKey {
        switch selectedCategory {
        case .myUnread where layoutProjection.authoredUnreadThreadCount == 0: return "No unread PR comments"
        case .reviewAttention where layoutProjection.reviewAttentionCount == 0: return "No PRs need my review"
        default: return "No matching PRs"
        }
    }

    private func rowSlot(_ id: PRPanelRowID, pr: PullRequest) -> some View {
        let available = interaction.isAvailable(id)
        let displayedPR = interaction.renderedFact(for: id.prID, fallback: pr)
        return makeRow(id, pr: displayedPR)
            .environment(\.panelDisplayRowID, id)
            .disabled(!available)
            .allowsHitTesting(available)
            .frame(height: interaction.protectsLayout ? interaction.protectedGeometry[.row(id)]?.height : nil, alignment: .top)
            .clipped()
            .opacity(available ? 1 : 0)
            .accessibilityHidden(!available)
            .overlay {
                if !available {
                    Text("PR no longer available")
                        .font(.system(size: PanelMetrics.metadataSize))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .accessibilityIdentifier("pr-unavailable-\(id.prID)")
                }
            }
            .overlay {
                if interaction.focusTarget == .row(id) {
                    RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .panelGeometry(.row(id))
    }

    private func configureInteraction() {
        // The coordinator's key routing and the button share one trigger.
        interaction.onRefresh = { triggerRefresh() }
        interaction.onOpenSettings = actions.openSettings
        interaction.onOpenRow = { actions.rowActions($0).onOpen() }
        interaction.searchIsEmpty = { searchText.isEmpty }
        interaction.onClearSearch = { updateQuery("") }
    }

    /// Reports that a refresh was triggered. Real busy state still comes from
    /// the snapshot, so the feedback cannot fake network progress.
    private func triggerRefresh() {
        // Read per command: a value captured at first appearance would keep the
        // shortcut blocked after the initial load finished.
        let busy = interaction.latestSnapshot?.prList.isLoading ?? snapshot.prList.isLoading
        guard !busy else { return }
        startRefreshFeedback()
        actions.refresh()
        interaction.endPointerInteractionAfterDispatch()
    }

    private func startRefreshFeedback() {
        refreshFeedbackTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) {
            if !reduceMotion { refreshRotation += 360 }
            refreshFeedbackIsActive = true
        }
        refreshFeedbackTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(PanelMotion.feedback(reduceMotion: reduceMotion)) { refreshFeedbackIsActive = false }
        }
    }

    private func resetRefreshFeedback() {
        refreshFeedbackTask?.cancel()
        refreshFeedbackTask = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            refreshFeedbackIsActive = false
            refreshRotation = 0
        }
    }

    private func updateQuery(_ query: String) {
        searchText = query
        interaction.updateSearchText(query)
    }

    private func onboardingStep(for section: PRSectionID) -> OnboardingManager.Step? {
        switch section {
        case .authored: return .myPRs
        case .reviewRequests: return .reviewRequests
        case .mergedToday: return .mergedToday
        case .mentioned, .directMentions: return nil
        }
    }

    private var followedSection: some View {
        let listedPRs = snapshot.prList.allPRs
        return VStack(alignment: .leading, spacing: 0) {
            headerChrome(HStack {
                Text("Following").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    showSubscription.toggle()
                } label: {
                    Label("Follow", systemImage: "dot.radiowaves.right")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Follow a pull request")
                .accessibilityLabel("Follow")
                .accessibilityIdentifier("panel-subscribe")
            })
            if showSubscription {
                PRSubscriptionForm(subscribe: actions.subscribeToPullRequest,
                                   close: { showSubscription = false }, keepResultVisible: true)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 8)
            }
            ForEach(snapshot.followedPRs, id: \.prNodeID) { followed in
                if let pr = listedPRs.first(where: { $0.graphqlNodeId == followed.prNodeID }) ?? followed.followedRow {
                    makeRow(nil, pr: pr, followed: followed)
                } else {
                    HStack {
                        if let url = followed.url {
                            Link(followed.title.isEmpty ? followed.reference.identifier : followed.title, destination: url)
                        } else {
                            Text(followed.title.isEmpty ? followed.reference.identifier : followed.title)
                        }
                        Spacer()
                        Button("Unfollow") { actions.unfollowPullRequest(followed) }
                            .controlSize(.small)
                    }
                    .padding(8)
                    .task {
                        await actions.loadFollowedPullRequest?(followed)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleFollow(_ pr: PullRequest, followed: MonitoredPR?) {
        followError = nil
        if let followed {
            actions.unfollowPullRequest(followed)
            return
        }
        guard pendingFollows.insert(pr.pinIdentifier).inserted else { return }
        Task { @MainActor in
            defer { pendingFollows.remove(pr.pinIdentifier) }
            do {
                try await actions.subscribeToPullRequest(pr.url.absoluteString)
            } catch {
                followError = error.localizedDescription
            }
        }
    }

    private func makeRow(_ id: PRPanelRowID?, pr: PullRequest, followed explicitFollow: MonitoredPR? = nil,
                         savedView: SavedViewRow? = nil, onSavedPin: (() -> Void)? = nil) -> PRRowView {
        let snapshot = layoutSnapshot
        let row = id.map { interaction.rowActions(for: $0, factory: actions.rowActions) } ?? actions.rowActions(pr.id)
        let extensions = snapshot.rowExtensions[pr.id] ?? PRRowExtensionState()
        let latest = interaction.latestFacts[pr.id] ?? pr
        let latestDescription = "\(latest.title), CI \(latest.ciStatus?.rawValue.lowercased() ?? "unavailable"), \(latest.unresolvedCount) unresolved threads, your review \(latest.myReviewStatus.map { String(describing: $0) } ?? "not requested")"
        let section = id?.section ?? (savedView != nil && pr.category.isMyPR ? .authored : nil)
        let canPin = section == .authored || section == .reviewRequests
        let followed = explicitFollow ?? self.snapshot.followedPRs.first {
            $0.reference.identifier.caseInsensitiveCompare(pr.pinIdentifier) == .orderedSame
        }
        return PRRowView(
            pr: pr,
            onOpen: row.onOpen,
            onOpenJira: row.onOpenJira,
            onCopyURL: row.onCopyURL,
            onMarkReviewCommentsRead: section == .authored ? row.onMarkReviewCommentsRead : nil,
            onMarkReviewCommentsUnread: section == .authored ? row.onMarkReviewCommentsUnread : nil,
            onRerunFailedCI: row.onRerunFailedCI,
            onUpdateBranchWithRebase: row.onUpdateBranchWithRebase,
            onLoadHoverDetail: id != nil || savedView != nil || interaction.latestFacts[pr.id] != nil ? row.onLoadHoverDetail : nil,
            onTogglePin: onSavedPin ?? (canPin ? row.onTogglePin : nil),
            onAnalyzeCIFailure: row.onAnalyzeCIFailure,
            onOpenRawDiagnostics: row.onOpenRawDiagnostics,
            onRunSkill: row.onRunSkill,
            onInstallBrowserUserscript: row.onInstallBrowserUserscript,
            onOpenBrowserIntegrationSettings: row.onOpenBrowserIntegrationSettings,
            onNotifyRaft: row.onNotifyRaft,
            onToggleFollow: { toggleFollow(pr, followed: followed) },
            isFollowed: followed != nil,
            runnableSkills: extensions.runnableSkills,
            extensionRun: extensions.extensionRun,
            extensionAnalysis: extensions.extensionAnalysis,
            extensionTags: extensions.extensionTags,
            isPinned: savedView?.isPinned ?? (canPin && snapshot.pinnedIdentifiers.contains(pr.pinIdentifier)),
            isOpening: snapshot.openingPRIDs.contains(pr.id),
            isUpdatingBranch: snapshot.updatingBranchPRIDs.contains(pr.id),
            isLoadingHoverDetail: snapshot.loadingHoverDetailPRIDs.contains(pr.id),
            showCIStatus: section != .mergedToday,
            showConflictStatus: section != .mergedToday,
            showMyReviewStatus: snapshot.configuration.showMyReviewStatus,
            showCmuxStatus: snapshot.configuration.openAtCmuxFirst,
            jiraMetadataEnabled: snapshot.jiraConnectionState == .configured,
            searchText: interaction.displayedSearchText,
            onboardingManager: onboardingManager,
            approvalOnboardingPRID: firstVisibleApprovalPRID,
            reviewStatusOnboardingPRID: firstVisibleReviewStatusPRID,
            now: snapshot.now,
            latestFactsDescription: latestDescription,
            savedViewBlockers: savedView?.blockers ?? []
        )
    }

    @ViewBuilder
    private func sectionBlock(
        _ section: PRSectionID,
        count: Int,
        onboardingStep: OnboardingManager.Step? = nil
    ) -> some View {
        let visible = count > 0
            || interaction.focusTarget == .section(section)
            || interaction.scrollAnchor == .section(section)
        if visible {
            let style = selectedCategory.sectionHeaderStyle
            Section {
                if style != .collapsible || interaction.isSectionExpanded(section) {
                    sectionRows(section)
                }
            } header: {
                Group {
                    if style == .collapsible {
                        collapsibleHeader(section, count: count, onboardingStep: onboardingStep)
                    } else if style != .hidden {
                        fixedHeader(section, count: count)
                    } else {
                        Color.clear.frame(height: 0)
                    }
                }
                .id(PanelFocusTarget.section(section))
                .panelGeometry(.section(section))
            }
        }
    }

    private func displayedRowIDs(for section: PRSectionID) -> [PRPanelRowID] {
        layoutProjection.displayedRowIDs(for: section, in: selectedCategory)
    }

    private func sectionRows(_ section: PRSectionID) -> some View {
        ForEach(displayedRowIDs(for: section), id: \.self) { id in
            if let pr = layoutProjection.pr(for: id) {
                rowSlot(id, pr: pr)
                    .id(PanelFocusTarget.row(id))
            }
        }
    }

    /// Shared chrome of every section header, collapsible or fixed.
    private func headerChrome<Content: View>(_ content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.top, 12)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func collapsibleHeader(
        _ section: PRSectionID,
        count: Int,
        onboardingStep: OnboardingManager.Step? = nil
    ) -> some View {
        let expanded = interaction.isSectionExpanded(section)
        let header = Button {
            interaction.toggleSection(section)
        } label: {
            headerChrome(
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 10)

                    Text(section.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    Text("(\(count))")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    Spacer(minLength: 0)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(section == .mergedToday ? "Merged in the last 24 hours. \(expanded ? "Collapse section" : "Expand section")" : (expanded ? "Collapse section" : "Expand section"))
        .accessibilityLabel(Text(section.title))
        .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
        .accessibilityIdentifier("panel-section-\(section.rawValue)")
        .focused($nativeControlFocus, equals: .section(section))
        .overlay {
            if interaction.focusTarget == .section(section) {
                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 1).allowsHitTesting(false)
            }
        }

        return Group {
            if let onboardingStep {
                header.panelOnboardingAnchor(onboardingManager, step: onboardingStep)
            } else {
                header
            }
        }
    }

    /// Mentions labels stay fixed: they separate roles without an expand or
    /// collapse affordance, so a section's rows are always available.
    private func fixedHeader(_ section: PRSectionID, count: Int) -> some View {
        headerChrome(
            HStack(spacing: 6) {
                Color.clear.frame(width: 10, height: 0)
                (Text(section.title).font(.system(size: 11, weight: .semibold))
                    + Text(" (\(count))").font(.system(size: 11)))
                    .foregroundColor(.secondary)
                    .accessibilityLabel(Text(section.title))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("panel-section-\(section.rawValue)")
                Spacer(minLength: 0)
            }
        )
    }

    // MARK: - States

    private var loadingView: some View {
        VStack(spacing: 12) {
            if !reduceMotion { ProgressView().controlSize(.small) }
            Text("Loading PRs…")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ error: Error) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32))
                .foregroundColor(.orange)

            Text("Failed to load PRs")
                .font(.headline)

            Text(error.localizedDescription)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button("Retry") {
                actions.refresh()
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func staleDataBanner(_ error: Error) -> some View {
        let snapshot = layoutSnapshot
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text("Refresh failed")
                    .font(.system(size: 12, weight: .semibold))

                Text("Showing data updated \(formatRelativeTime(snapshot.prList.lastUpdated)).")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)

                Text(error.localizedDescription)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("Retry") {
                actions.refresh()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 8)
        .padding(.top, 4)
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 32))
                .foregroundColor(.secondary)

            Text("No pull requests")
                .font(.headline)

            Text("You have no open PRs or review requests")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer

    private var footerView: some View {
        HStack(spacing: 6) {
            Button { showSyncDetails.toggle() } label: {
                HStack(spacing: 4) {
                    if interaction.hasPendingOrder {
                        Text("List order pending")
                        if let error = snapshot.actionError { Image(systemName: "exclamationmark.triangle").help(error) }
                    } else if let error = snapshot.actionError, error != layoutSnapshot.actionError {
                        Text("Action needs attention").help(error)
                    } else if snapshot.prList.isLoading {
                        if !reduceMotion { ProgressView().controlSize(.mini) }
                        Text("Updating…")
                    } else if isLowQuota(snapshot.rateLimitInfo) {
                        Image(systemName: "exclamationmark.triangle")
                        Text("GraphQL limited")
                        if snapshot.rateLimitInfo.resetDate > snapshot.now {
                            Text(snapshot.rateLimitInfo.resetDate, style: .time)
                        }
                    } else {
                        syncLabel(relativeTo: snapshot.now)
                    }
                    Image(systemName: "info.circle")
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Synchronization and API details")
            .accessibilityLabel("Synchronization details")
            .accessibilityValue(interaction.hasPendingOrder ? "List order pending" : (snapshot.actionError ?? ""))
            .panelOnboardingAnchor(onboardingManager, step: .unresolvedComments, arrow: .top)
            .popover(isPresented: $showSyncDetails, arrowEdge: .top) { syncDetails }
            quotaView

            Button(action: actions.openActivity) {
                HStack(spacing: 3) {
                    Image(systemName: "tray.full")
                        .font(.system(size: PanelMetrics.symbolSize))
                    if interaction.activityReminderCountForLayout > 0 {
                        Text("\(interaction.activityReminderCountForLayout)").monospacedDigit()
                    }
                }
                .frame(minWidth: PanelMetrics.toolSize, minHeight: PanelMetrics.toolSize)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .delayedHoverTooltip(String(localized: "Activity reminders"))
            .accessibilityLabel("Activity")
            .accessibilityValue("\(snapshot.activityReminderCount) reminders")
            .accessibilityIdentifier("panel-activity")

            Button(action: actions.openSettings) {
                Image(systemName: "gear")
                    .font(.system(size: PanelMetrics.symbolSize))
                    .frame(minWidth: PanelMetrics.toolSize, minHeight: PanelMetrics.toolSize)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .delayedHoverTooltip(String(localized: "Settings"))
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("panel-settings")
            .panelOnboardingAnchor(onboardingManager, step: .repoFilter)
        }
        .font(.system(size: PanelMetrics.metadataSize))
        .foregroundStyle(.secondary)
        .padding(.horizontal, PanelMetrics.inset)
        .frame(minHeight: PanelMetrics.footerHeight)
    }

    private var footerQuota: (name: String, info: RateLimitInfo) {
        let quotas = [("REST", snapshot.restRateLimitInfo), ("GraphQL", snapshot.rateLimitInfo)]
            .filter { $0.1.isAvailable && $0.1.limit > 0 }
        guard let lowest = quotas.min(by: {
            Double($0.1.remaining) / Double($0.1.limit) < Double($1.1.remaining) / Double($1.1.limit)
        }) else { return ("API", .empty) }
        return lowest
    }

    private var quotaHoverText: String {
        [quotaDetailText("GraphQL", info: snapshot.rateLimitInfo),
         quotaDetailText("REST", info: snapshot.restRateLimitInfo)].joined(separator: "\n")
    }

    private func quotaDetailText(_ name: String, info: RateLimitInfo) -> String {
        guard info.isAvailable else { return "\(name): unavailable" }
        let quota = "\(name): \(info.remaining) remaining of \(info.limit)"
        guard info.resetDate > snapshot.now else { return quota }
        return "\(quota), resets \(Self.absoluteDateFormatter.string(from: info.resetDate))"
    }

    private var quotaView: some View {
        let quota = footerQuota
        let info = quota.info
        let ratio = info.limit > 0 ? Double(info.remaining) / Double(info.limit) : 1
        let color: Color = !info.isAvailable ? .secondary : info.remaining == 0 ? .red : isLowQuota(info) ? .orange : .secondary
        return Text("\(quota.name) \(info.isAvailable ? "\(info.remaining.formatted())/\(info.limit.formatted())" : "—")")
            .font(.system(size: 9))
            .monospacedDigit()
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Lowest API quota: \(quota.name) \(info.isAvailable ? "\(info.remaining.formatted())/\(info.limit.formatted())" : "—"). \(quotaHoverText)")
            .accessibilityValue("\(quota.name) is \(ratio.formatted(.percent.precision(.fractionLength(0)))) remaining")
            .delayedHoverTooltip(quotaHoverText)
            .accessibilityIdentifier("panel-quota")
    }

    private func isLowQuota(_ info: RateLimitInfo) -> Bool {
        guard info.isAvailable, info.limit > 0 else { return false }
        return info.isLow || Double(info.remaining) / Double(info.limit) < 0.15
    }


    private func syncLabel(relativeTo now: Date) -> some View {
        Text("Updated \(Self.relativeDateFormatter.localizedString(for: snapshot.prList.lastUpdated, relativeTo: now))")
    }

    private var syncDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Synchronization").font(.headline)
            Text("Last updated: \(Self.absoluteDateFormatter.string(from: snapshot.prList.lastUpdated))")
            quotaDetail("GraphQL", info: snapshot.rateLimitInfo)
            quotaDetail("REST", info: snapshot.restRateLimitInfo)
            Divider()
            Text("\(snapshot.prList.totalUnresolvedCount) unresolved threads")
            Text("\(snapshot.prList.authoredUnreadUnresolvedCount) unread unresolved threads on your PRs")
            Text("\(snapshot.prList.unansweredDirectMentionCount) unanswered direct mentions")
            Text("\(snapshot.activityReminderCount) Activity reminders")
        }
        .font(.system(size: PanelMetrics.metadataSize))
        .padding(PanelMetrics.inset)
        .frame(maxWidth: 340, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func quotaDetail(_ name: String, info: RateLimitInfo) -> some View {
        if info.isAvailable {
            Text("\(name): \(info.remaining) remaining of \(info.limit)")
            if info.resetDate > snapshot.now {
                Text("\(name) reset: \(Self.absoluteDateFormatter.string(from: info.resetDate))")
            }
        } else {
            Text("\(name) API quota unavailable")
        }
    }

    private static let absoluteDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .long
        return formatter
    }()

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private func formatRelativeTime(_ date: Date) -> String {
        Self.relativeDateFormatter.localizedString(for: date, relativeTo: snapshot.now)
    }


    private var onboardingAvailableSteps: Set<OnboardingManager.Step> {
        guard snapshot.prList.hasUsableData else {
            return []
        }

        var steps: Set<OnboardingManager.Step> = [.filter, .repoFilter]

        if !snapshot.projection.authoredPRs.isEmpty {
            steps.insert(.myPRs)
        }
        if !snapshot.projection.reviewRequestPRs.isEmpty {
            steps.insert(.reviewRequests)
        }
        if !snapshot.projection.mergedLast24hPRs.isEmpty {
            steps.insert(.mergedToday)
        }
        if snapshot.prList.totalUnresolvedCount > 0 {
            steps.insert(.unresolvedComments)
        }
        if firstVisibleReviewStatusPRID != nil {
            steps.insert(.myReviewStatus)
        }
        if firstVisibleApprovalPRID != nil {
            steps.insert(.approvals)
        }

        return steps
    }

    private func syncOnboardingState() {
        onboardingManager?.updateAvailableSteps(onboardingAvailableSteps)

        if snapshot.prList.hasUsableData {
            onboardingManager?.startIfNeeded()
        }
    }
}

/// Drives the filter disclosure and the host window height from one interpolated
/// value, so SwiftUI content and the AppKit host can never disagree mid-animation.
private struct AnimatedPanelLayout<Content: View>: View, Animatable {
    var facetHeight: CGFloat
    let maximumHeight: CGFloat
    let interaction: PanelInteractionCoordinator
    let content: (CGFloat) -> Content

    var animatableData: CGFloat {
        get { facetHeight }
        set { facetHeight = newValue }
    }

    var body: some View {
        let height = PanelMetrics.contentHeight(facetHeight: facetHeight, maximumHeight: maximumHeight)
        content(facetHeight)
            .frame(width: PanelMetrics.width, height: height, alignment: .top)
            .background(PanelWindowBinding(
                interaction: interaction,
                contentSize: NSSize(width: PanelMetrics.width, height: height)
            ))
    }
}

private struct PanelCategoryButtonStyle: ButtonStyle {
    let category: PRPanelCategory
    @Binding var pressedCategory: PRPanelCategory?

    func makeBody(configuration: SwiftUI.ButtonStyleConfiguration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { pressed in
                if pressed {
                    pressedCategory = category
                } else if pressedCategory == category {
                    pressedCategory = nil
                }
            }
    }
}

/// Keep native glass sampling separate from SwiftUI's stationary text and hit targets.
@available(macOS 26.0, *)
private struct PanelCategoryGlassMaterial: NSViewRepresentable {
    let selected: PRPanelCategory
    let hovered: PRPanelCategory?
    let pressed: PRPanelCategory?
    let reduceMotion: Bool
    let increasedContrast: Bool
    let badgeRects: [PRPanelCategory: CGRect]

    func makeNSView(context: Context) -> PanelCategoryGlassView { PanelCategoryGlassView() }

    func updateNSView(_ view: PanelCategoryGlassView, context: Context) {
        view.configure(
            selected: selected, hovered: hovered, pressed: pressed,
            reduceMotion: reduceMotion, increasedContrast: increasedContrast,
            badgeRects: badgeRects
        )
    }
}

@available(macOS 26.0, *)
private final class PanelCategoryGlassView: NSView {
    private let container = NSGlassEffectContainerView()
    private let surface = NSView()
    private let selection = NSGlassEffectView()
    private let hover = NSGlassEffectView()
    private var selectedCategory: PRPanelCategory = .all
    private var hoveredCategory: PRPanelCategory?
    private var pressedCategory: PRPanelCategory?
    private var reduceMotion = false
    private var increasedContrast = false
    private var measuredSize: NSSize = .zero
    private var badgeRects: [PRPanelCategory: CGRect] = [:]
    private var isStretching = false
    private var selectionGeneration = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        container.spacing = 4
        container.contentView = surface
        addSubview(container)
        surface.addSubview(selection)
        surface.addSubview(hover)
        selection.cornerRadius = 14
        hover.cornerRadius = 14
        selection.wantsLayer = true
        hover.wantsLayer = true
        hover.alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard measuredSize != bounds.size else { return }
        measuredSize = bounds.size
        container.frame = bounds
        surface.frame = container.bounds
        position(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateContrast()
    }

    func configure(selected: PRPanelCategory, hovered: PRPanelCategory?, pressed: PRPanelCategory?,
                   reduceMotion: Bool, increasedContrast: Bool,
                   badgeRects: [PRPanelCategory: CGRect] = [:]) {
        let pressChanged = pressedCategory != pressed
        let previousSelection = selectedCategory
        let selectionChanged = previousSelection != selected
        var changed = selectionChanged || hoveredCategory != hovered || pressChanged || self.reduceMotion != reduceMotion
        selectedCategory = selected
        hoveredCategory = hovered
        pressedCategory = pressed
        self.reduceMotion = reduceMotion
        if self.badgeRects != badgeRects {
            self.badgeRects = badgeRects
            changed = true
        }
        if self.increasedContrast != increasedContrast {
            self.increasedContrast = increasedContrast
            updateContrast()
        }
        // Ordinary snapshot updates must not snap an in-flight animation to its destination.
        if changed {
            position(
                animated: !reduceMotion && window != nil,
                duration: pressChanged && !selectionChanged ? 0.10 : 0.16,
                from: selectionChanged ? previousSelection : nil
            )
        }
    }

    private func updateContrast() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selection.layer?.borderWidth = increasedContrast ? 1 : 0
            hover.layer?.borderWidth = increasedContrast ? 1 : 0
            selection.layer?.borderColor = NSColor.labelColor.cgColor
            hover.layer?.borderColor = NSColor.labelColor.cgColor
        }
    }

    private func position(animated: Bool, duration: TimeInterval = 0.24, from previous: PRPanelCategory? = nil) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let width = max(0, (bounds.width - CGFloat(PRPanelCategory.tabs.count - 1) * 2) / CGFloat(PRPanelCategory.tabs.count))
        let hoveredBadge = hoveredCategory.flatMap { $0 != $0.tab && $0.tab == selectedCategory.tab ? $0 : nil }
        let selectedBadge = selectedCategory != selectedCategory.tab ? selectedCategory : nil
        let hoverCategory = hoveredBadge ?? selectedBadge ?? hoveredCategory ?? pressedCategory
        let selectedInset: CGFloat = pressedCategory?.tab == selectedCategory.tab ? 1.5 : 0
        let hoverInset: CGFloat = pressedCategory != nil && pressedCategory == hoverCategory ? 2.5 : 2
        let selectedFrame = frame(for: selectedCategory.tab, tabWidth: width).insetBy(dx: selectedInset, dy: selectedInset)
        let hoverFrame = frame(for: hoverCategory ?? selectedCategory.tab, tabWidth: width).insetBy(dx: hoverInset, dy: hoverInset)
        let hoverOpacity: CGFloat = hoverCategory != nil && (hoverCategory != selectedCategory.tab) ? 1 : 0
        let switching = previous.map { $0.tab != selectedCategory.tab } ?? false
        // A non-switch update (hover/press/snapshot) that lands while a stretch is in flight
        // must not cut it short or un-park the hover chip; let the running animation finish.
        if isStretching && !switching { return }
        // During a switch the selection pill stretches across two cells; a second glass shape
        // nearby makes the container blend/space the chips apart and warp the pill. Park the
        // hover chip at zero size so only the stretching pill exists.
        NSAnimationContext.runAnimationGroup { context in
            if switching && animated {
                context.duration = 0
                hover.animator().frame = .zero
                hover.animator().alphaValue = 0
            } else {
                context.duration = animated ? duration : 0
                hover.animator().frame = hoverFrame
                hover.animator().alphaValue = hoverOpacity
            }
        }
        if switching, animated, let previous {
            startStretch(from: previous, to: selectedFrame, tabWidth: width, duration: duration)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? duration : 0
            selection.animator().frame = selectedFrame
        }
    }

    /// On a tab switch the single glass pill stretches to span the source and target cells,
    /// then contracts onto the target — the Owner-approved "整体拉长跨两格" motion.
    private func startStretch(from previousTab: PRPanelCategory, to targetFrame: NSRect, tabWidth: CGFloat, duration: TimeInterval) {
        isStretching = true
        selectionGeneration += 1
        let generation = selectionGeneration
        let fromFrame = frame(for: previousTab.tab, tabWidth: tabWidth)
        let span = fromFrame.union(targetFrame)
        let selectionView = selection
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration * 0.42
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            selectionView.animator().frame = span
        }, completionHandler: { [weak self] in
            guard let self, generation == self.selectionGeneration else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration * 0.58
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                selectionView.animator().frame = targetFrame
            }, completionHandler: { [weak self] in
                guard let self, generation == self.selectionGeneration else { return }
                self.isStretching = false
                // Reconcile the hover chip and the pill's resting frame with the state that
                // may have changed while the stretch was running (e.g. the pointer moved).
                self.position(animated: false)
            })
        })
    }

    private func frame(for category: PRPanelCategory, tabWidth: CGFloat) -> NSRect {
        let index = PRPanelCategory.tabs.firstIndex(of: category.tab) ?? 0
        let x = CGFloat(index) * (tabWidth + 2)
        if category != category.tab {
            if let rect = badgeRects[category], rect.width > 0 {
                return NSRect(x: rect.minX, y: 0, width: rect.width, height: bounds.height)
            }
            return NSRect(x: x + tabWidth - categoryBadgeFallbackWidth, y: 0,
                          width: categoryBadgeFallbackWidth, height: bounds.height)
        }
        return NSRect(x: x, y: 0, width: tabWidth, height: bounds.height)
    }
}


private extension View {
    @ViewBuilder
    func panelOnboardingAnchor(
        _ manager: OnboardingManager?,
        step: OnboardingManager.Step,
        arrow: Edge = .bottom
    ) -> some View {
        if let manager {
            onboardingAnchor(manager, step: step, arrow: arrow)
        } else {
            self
        }
    }
}

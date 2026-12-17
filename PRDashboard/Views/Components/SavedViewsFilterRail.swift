import SwiftUI
import UniformTypeIdentifiers

/// What Settings' drag layer needs from the rail, and what the rail needs from Settings.
///
/// The rail knows where the slots are; Settings knows what a drag means. Keeping the two apart is
/// what lets the menu bar pass `nil` and stay a plain row.
struct RailDragSupport {
    /// Whether this slot may start a drag. Settings allows filled slots, never the fixed one.
    var canDrag: (Int) -> Bool = { _ in false }
    /// The text a drag carries: the view id in that slot.
    var payload: (Int) -> String = { _ in "" }
    /// What dropping `viewID` on this slot would do. The rail draws the answer, so the promise the
    /// pointer makes and the mutation the drop performs cannot disagree.
    var effect: (Int, String) -> PinnedSlots.DropEffect = { _, _ in .none }
    /// Takes the drop. Returns whether the rail should keep the hover highlight.
    var drop: (Int, String) -> Bool

    init(
        canDrag: @escaping (Int) -> Bool = { _ in false },
        payload: @escaping (Int) -> String = { _ in "" },
        effect: @escaping (Int, String) -> PinnedSlots.DropEffect = { _, _ in .none },
        drop: @escaping (Int, String) -> Bool
    ) {
        self.canDrag = canDrag
        self.payload = payload
        self.effect = effect
        self.drop = drop
    }
}

/// The one row of the menu bar: `All`, then up to three pinned views, in a single line.
///
/// The menu bar and Settings' preview draw this same view from the same `[SavedViewsRailItem]`,
/// so the two cannot disagree about order or about which cell has a number. What goes in a cell
/// is decided by `SavedViewsRail.items(slots:…)`; this view only draws it.
///
/// The label and the number are two separate buttons: the label switches views, the number toggles
/// that view's high-priority sub-filter. A cell with no number has no number button at all.
///
/// The fixed first cell neither accepts a drop nor starts a drag — it is a slot, not a view, and
/// nothing should be able to replace it by accident.
///
/// Not yet here: the glass material. `PRPanelView` owns the AppKit glass today and this view uses
/// the plain capsule so Settings can consume the component now; the glass moves here next rather
/// than being written a second time.
struct SavedViewsFilterRail: View {
    let items: [SavedViewsRailItem]
    /// The cell drawn as selected: the current view's id, or the fixed cell's id for the whole list.
    let selection: String?
    /// Settings' preview: shows the locked first cell and the free slots as drop targets.
    let isPreview: Bool
    let isEnabled: Bool
    let onSelect: (String) -> Void
    let onToggleNumber: (String) -> Void
    /// The keyboard shortcut number a slot carries, `nil` when it has none.
    ///
    /// Settings' preview draws it beside the title, because a shortcut worth learning should be
    /// visible where the arrangement is edited. The bar itself stays uncluttered: it carries the
    /// same words in the tooltip and the accessibility label instead of adding a glyph to every cell.
    ///
    /// The bar also binds it, and only the bar: the number comes from the slot's position, so the
    /// key and the cell can never disagree. A preview draws a draft arrangement, where a key that is
    /// not saved yet would promise something the panel does not do.
    var keyHint: ((String) -> Int?)? = nil
    var drag: RailDragSupport? = nil
    /// Draw the glass pill at its destination even when the slots change (a Profile switch). Set by
    /// the menu bar's cross-dissolve; Settings' preview and ordinary in-Profile changes leave it off
    /// so the pill slides.
    var snapFrames: Bool = false

    private let cellSpacing: CGFloat = 2
    private let inkInset: CGFloat = 8
    private static let space = "saved-views-rail-space"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var slotFrames: [String: CGRect] = [:]
    @State private var hoveredID: String?
    @State private var pressedID: String?

    var body: some View {
        HStack(spacing: cellSpacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                RailCell(
                    item: item,
                    index: index,
                    isSelected: selection == item.id,
                    isPreview: isPreview,
                    isEnabled: isEnabled,
                    inkInset: inkInset,
                    onSelect: onSelect,
                    onToggleNumber: onToggleNumber,
                    keyHint: keyHint?(item.id),
                    drag: drag,
                    onHover: { isInside in
                        if isInside, hoveredID != item.id {
                            hoveredID = item.id
                        } else if !isInside, hoveredID == item.id {
                            hoveredID = nil
                        }
                    },
                    onPress: { isDown in
                        if isDown {
                            pressedID = item.id
                        } else if pressedID == item.id {
                            pressedID = nil
                        }
                    }
                )
                .background {
                    // Report the slot's real frame: the glass follows the layout, it does not
                    // recompute it. A slot that draws no pill reports nothing.
                    if item.isSelectable {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: SlotFrameKey.self,
                                value: [item.id: proxy.frame(in: .named(Self.space))]
                            )
                        }
                    }
                }
            }
        }
        .coordinateSpace(name: Self.space)
        .onPreferenceChange(SlotFrameKey.self) { slotFrames = $0 }
        .background {
            if #available(macOS 26.0, *), !reduceTransparency {
                PanelSlotGlassMaterial(
                    frames: slotFrames,
                    selected: selection,
                    hovered: hoveredID,
                    pressed: pressedID,
                    reduceMotion: reduceMotion,
                    increasedContrast: contrast == .increased,
                    snapFrames: snapFrames
                )
                .allowsHitTesting(false)
            }
        }
        // `children: .contain` first: without it the identifier below turns the row into one
        // element and every button inherits it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("saved-views-rail")
    }
}

/// One cell. It holds the hover state a drop needs, which is why it is a view of its own.
private struct RailCell: View {
    let item: SavedViewsRailItem
    let index: Int
    let isSelected: Bool
    let isPreview: Bool
    let isEnabled: Bool
    let inkInset: CGFloat
    let onSelect: (String) -> Void
    let onToggleNumber: (String) -> Void
    let keyHint: Int?
    let drag: RailDragSupport?
    let onHover: (Bool) -> Void
    let onPress: (Bool) -> Void

    @State private var isTargeted = false
    @State private var effect: PinnedSlots.DropEffect = .none
    /// Bumped every time the pointer enters, leaves or drops. The payload arrives asynchronously, so
    /// a result that lands after the pointer has moved on must not paint this cell.
    @State private var dropGeneration = 0

    private var canStartDrag: Bool {
        item.kind == .view && isEnabled && drag?.canDrag(index) == true
    }

    private var acceptsDrop: Bool {
        // The fixed cell is never a drop target, even though it is a cell like any other.
        isEnabled && drag != nil && item.kind != .all
    }

    var body: some View {
        Group {
            switch item.kind {
            case .empty:
                placeholder
            case .all, .view, .unresolvable:
                filledCell
            }
        }
        // The cell is the width the bar gives it, and the group inside it is centred rather than
        // stretched: a long title is compressed to the cell and truncates, while the number keeps
        // its ideal width (`fixedSize` below) so it never becomes a sliver.
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        // The cell, not the words, is the thing a click lands on. It is a gesture rather than a
        // second button on purpose: a button here would either be anonymous in the accessibility
        // tree or share `rail-slot-<id>` with the title button, and `firstMatch` would be a coin
        // toss. The words keep their own button so a test can read where they sit and prove they
        // are centred; the gesture covers everything the words do not.
        //
        // One consequence to keep in mind, because it is deliberate: the element named
        // `rail-slot-<id>` is the words, so its frame is narrower than the area that answers a
        // click. Reading that frame as "how wide this slot is" would be wrong. The two are held
        // together by `testAClickInTheSpaceBesideTheWordsStillSelectsTheCell`, which clicks 12pt
        // outside the element and requires the view to switch — measuring the element cannot say
        // this, clicking can.
        .onTapGesture { if isEnabled { onSelect(item.id) } }
        .background {
            // Without the glass (Reduce Transparency, or an OS older than 26) the selection still
            // has to be visible, so a plain pill stands in for the glass track. It belongs to the
            // cell: drawn on the words it would shrink to the width of the title.
            if item.isSelectable, isSelected, #unavailable(macOS 26.0) {
                Capsule().fill(Color.primary.opacity(0.12))
            }
        }
        .overlay {
            if isTargeted {
                // Orange means a view leaves the bar; accent means nothing is lost, it only moves
                // along. The colour is a hint — the words live in `accessibilityValue` below.
                Capsule().strokeBorder(effect == .replaces ? Color.orange : Color.accentColor, lineWidth: 1.5)
            }
        }
        .accessibilityValue(Text(isTargeted ? effectWords : ""))
        .onHover(perform: onHover)
        // The bar takes clicks and nothing else: no drag, no drop, no extra gesture to compete with
        // the click. Dragging belongs to the arrangement, and the arrangement is edited in Settings.
        .modifier(DropTarget(index: index, isEnabled: isPreview && acceptsDrop, drag: drag,
                             isTargeted: $isTargeted, effect: $effect, generation: $dropGeneration))
        .modifier(DragSource(isEnabled: isPreview && canStartDrag, payload: { drag?.payload(index) ?? "" }))
    }

    private var filledCell: some View {
        // Every box hugs its own text, and the cell centres the group as one thing: the title and
        // its number read as a single centred label. Growing a box to fill the cell is what pushed
        // the words to the left edge in the previous revision — the whole cell is clickable through
        // the tap gesture on the cell itself, so nothing here has to be wider than its words.
        HStack(spacing: 4) {
            labelButton
            if isPreview, let keyHint {
                Text("\u{2318}\(keyHint)")
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            if let countText = item.countText {
                numberButton(countText)
            }
        }
        // The gutter is symmetric and on the row: a strip that belongs to no box is now covered by
        // the cell's tap gesture, so no trailing inset has to be smuggled into the last box.
        .padding(.horizontal, inkInset)
        .overlay {
            if isPreview, item.kind == .all {
                // The fixed cell cannot be removed or replaced; the preview says so once, here.
                Image(systemName: "lock.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("saved-views-rail-lock")
                    .offset(x: 1, y: -8)
            }
        }
    }

    private var shortcutWords: String? {
        keyHint.map { String(localized: "Command \($0)") }
    }

    /// What the drop would do, in words an assistive reader gets the same way a sighted reader gets
    /// the colour.
    private var effectWords: String {
        switch effect {
        case .replaces: return String(localized: "Drop replaces the view in this slot")
        case .moves: return String(localized: "Drop moves the view here, the others shift along")
        case .inserts: return String(localized: "Drop adds the view here, the others shift along")
        case .none: return ""
        }
    }

    private var labelHelp: String {
        if item.kind == .unresolvable {
            return String(localized: "This view is not available in this build")
        }
        guard let shortcutWords else { return item.title }
        return "\(item.title) (\(shortcutWords))"
    }

    private var labelAccessibilityText: String {
        var label = keyHint == nil ? item.title : "\(item.title), \(shortcutWords ?? "")"
        if isSelected && !isPreview { label += ", " + String(localized: "Selected") }
        return label
    }

    private var labelButton: some View {
        Button {
            onSelect(item.id)
        } label: {
            Text(item.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .font(.system(size: 11))
                .fontWeight(item.kind == .all ? .semibold : .regular)
                .foregroundStyle(item.kind == .unresolvable ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                // The words only. A click in the space around them reaches the cell's own tap
                // gesture, so this button does not need to be widened to cover the slot.
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        // Press feedback comes from the button, not from a second gesture beside it. A
        // `DragGesture(minimumDistance: 0)` runs alongside the click recogniser, and on macOS that
        // is a click that needs a second try.
        .buttonStyle(RailPressStyle(onPress: onPress))
        .modifier(SlotShortcut(index: isPreview ? nil : keyHint))
        .disabled(!isEnabled)
        .help(labelHelp)
        .accessibilityLabel(Text(labelAccessibilityText))
        .accessibilityIdentifier("rail-slot-\(item.id)")
    }

    private func numberButton(_ countText: String) -> some View {
        Button {
            onToggleNumber(item.id)
        } label: {
            HStack(spacing: 2) {
                // Decorative: the number's own label already says what this counts, and an image
                // element here would add a stop of its own to an assistive reader.
                if let symbol = item.badgeSymbol {
                    Image(systemName: symbol)
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
                Text(countText)
                    .monospacedDigit()
                    .font(.system(size: 10))
            }
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background {
                    Capsule().fill(item.isSubFilterOn ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08))
                }
                .foregroundStyle(item.isSubFilterOn ? Color.white : Color.secondary)
                // The number's own zone: tall enough to hit without aiming, and no wider than its
                // own column, so a click here toggles the filter and never also switches views.
                .padding(.leading, 3)
                .padding(.trailing, 3)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .fixedSize()
        .buttonStyle(.plain)
        // A number with no filter behind it is a read-out, not a button that does nothing.
        .disabled(!isEnabled || !item.hasSubFilter)
        .accessibilityLabel(Text(item.isSubFilterOn ? "\(countText), filtered, \(item.title)" : "\(countText), \(item.title)"))
        .accessibilityIdentifier("rail-count-\(item.id)")
    }

    private var placeholder: some View {
        Text("Drag a view here")
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .padding(.horizontal, inkInset)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .foregroundStyle(isTargeted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
            }
            .accessibilityLabel(Text("Empty slot \(index + 1), drag a view here"))
            .accessibilityIdentifier("rail-slot-empty-\(index)")
    }
}

/// Reports a press from the button's own state.
///
/// The cell used to add a `DragGesture(minimumDistance: 0)` beside the button to know it was being
/// held. Two recognisers competing for one click is how a menu-bar slot ends up needing a second
/// try, and the button already knows: `isPressed` is the same fact without the contest.
private struct RailPressStyle: ButtonStyle {
    let onPress: (Bool) -> Void

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { isPressed in onPress(isPressed) }
    }
}

/// Takes a drop on one slot and tells the cell whether the pointer is over it, and whether what it
/// carries would replace what is already there. A plain `onDrop(isTargeted:)` cannot answer the
/// second question, because the answer depends on the payload.
private struct DropTarget: ViewModifier {
    let index: Int
    let isEnabled: Bool
    let drag: RailDragSupport?
    @Binding var isTargeted: Bool
    @Binding var effect: PinnedSlots.DropEffect
    @Binding var generation: Int

    func body(content: Content) -> some View {
        if isEnabled, let drag {
            content.onDrop(of: [.text, .plainText], delegate: RailDropDelegate(
                index: index,
                drag: drag,
                isTargeted: $isTargeted,
                effect: $effect,
                generation: $generation
            ))
        } else {
            content
        }
    }
}

private struct RailDropDelegate: DropDelegate {
    let index: Int
    let drag: RailDragSupport
    @Binding var isTargeted: Bool
    @Binding var effect: PinnedSlots.DropEffect
    @Binding var generation: Int

    private static let types: [UTType] = [.text, .plainText]

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: Self.types)
    }

    func dropEntered(info: DropInfo) {
        isTargeted = true
        // The payload arrives asynchronously; until it does, the cell highlights as a plain drop.
        generation &+= 1
        let mine = generation
        guard let provider = info.itemProviders(for: Self.types).first else { return }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let viewID = object as? String, !viewID.isEmpty else { return }
            Task { @MainActor in
                // The pointer may have left, or a different drag may have started, while the payload
                // was loading. A late answer describes a drop that is no longer happening.
                guard generation == mine else { return }
                effect = drag.effect(index, viewID)
            }
        }
    }

    func dropExited(info: DropInfo) {
        generation &+= 1
        isTargeted = false
        effect = .none
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: Self.types).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let viewID = object as? String, !viewID.isEmpty else { return }
            Task { @MainActor in
                generation &+= 1
                isTargeted = false
                effect = .none
                _ = drag.drop(index, viewID)
            }
        }
        return true
    }
}

/// Binds one slot's key, when the slot has one and this is the real bar.
private struct SlotShortcut: ViewModifier {
    let index: Int?

    func body(content: Content) -> some View {
        if let index, (1...PinnedSlots.slotCount).contains(index) {
            content.keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
        } else {
            content
        }
    }
}

/// Starts a drag from one slot when Settings says that slot may be dragged.
private struct DragSource: ViewModifier {
    let isEnabled: Bool
    let payload: () -> String

    func body(content: Content) -> some View {
        if isEnabled {
            content.onDrag { NSItemProvider(object: payload() as NSString) }
        } else {
            content
        }
    }
}

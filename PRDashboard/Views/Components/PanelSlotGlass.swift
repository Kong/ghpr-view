import AppKit
import SwiftUI

/// The frames of the slots a `PanelSlotGlassMaterial` is asked to draw.
///
/// The track does not guess its geometry: whoever lays the slots out reports where they actually
/// are, and this key carries that up. One rail, one source of frames — menu bar and Settings'
/// preview therefore get the same pill in the same place.
struct SlotFrameKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

/// One glass track behind a row of slots, drawn by AppKit and driven by the slots' real frames.
///
/// The selection pill covers a whole slot — never the number inside it: an emphasis change that
/// also resized the glass would make the row look like it moved when it only got a filter.
///
/// Switching slots stretches the pill across the two neighbours and settles on the target
/// (0.16s, the motion approved for PR #28). Reduce Motion drops the stretch and the animation:
/// the pill arrives where it belongs without travelling.
@available(macOS 26.0, *)
struct PanelSlotGlassMaterial: NSViewRepresentable {
    let frames: [String: CGRect]
    let selected: String?
    let hovered: String?
    let pressed: String?
    let reduceMotion: Bool
    let increasedContrast: Bool
    /// Draw the pill at its destination without interpolating across arrangements (a Profile switch
    /// cross-dissolves instead of stretching the glass between two widths).
    let snapFrames: Bool

    func makeNSView(context: Context) -> PanelSlotGlassView { PanelSlotGlassView() }

    func updateNSView(_ view: PanelSlotGlassView, context: Context) {
        view.configure(
            frames: frames,
            selected: selected,
            hovered: hovered,
            pressed: pressed,
            reduceMotion: reduceMotion,
            increasedContrast: increasedContrast,
            snapFrames: snapFrames
        )
    }
}

@available(macOS 26.0, *)
final class PanelSlotGlassView: NSView {
    private let container = NSGlassEffectContainerView()
    private let surface = NSView()
    private let selection = NSGlassEffectView()
    private let hover = NSGlassEffectView()
    private var frames: [String: CGRect] = [:]
    private var selected: String?
    private var hovered: String?
    private var pressed: String?
    private var reduceMotion = false
    private var increasedContrast = false
    private var measuredSize: NSSize = .zero
    private var isStretching = false
    private var generation = 0
    /// Set the first time a selected slot actually resolves to a real frame. A glass that mounts
    /// before its slots have frames places nothing that round; the first round that *does* place the
    /// pill draws it at its destination, so it neither grows in nor animates from zero once real
    /// frames arrive.
    private var hasPlacedFirstFrame = false
    /// A cross-dissolve moves the pill to its destination without interpolating across the two
    /// arrangements' widths. Set for the one update that swaps arrangement, then cleared.
    private var snapFrames = false

    /// PR #28's approved motion: cross the two slots in the first 42% of the duration, settle in
    /// the rest.
    static let switchDuration: TimeInterval = 0.16

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        container.spacing = 4
        container.contentView = surface
        addSubview(container)
        surface.addSubview(selection)
        surface.addSubview(hover)
        selection.cornerRadius = 11
        hover.cornerRadius = 11
        selection.wantsLayer = true
        hover.wantsLayer = true
        hover.alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The glass is decoration: it must never eat a click meant for a slot button above it.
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

    func configure(frames: [String: CGRect], selected: String?, hovered: String?, pressed: String?,
                   reduceMotion: Bool, increasedContrast: Bool, snapFrames: Bool) {
        let previous = self.selected
        let selectionChanged = previous != selected
        let pressChanged = self.pressed != pressed
        let changed = selectionChanged || self.hovered != hovered || pressChanged
            || self.reduceMotion != reduceMotion || self.frames != frames
            || self.snapFrames != snapFrames
        self.frames = frames
        self.selected = selected
        self.hovered = hovered
        self.pressed = pressed
        self.reduceMotion = reduceMotion
        self.snapFrames = snapFrames
        if self.increasedContrast != increasedContrast {
            self.increasedContrast = increasedContrast
            updateContrast()
        }
        guard changed else { return }
        // A snapshot update must not snap an in-flight animation to its destination. `snapFrames`
        // forces the same for a cross-dissolve. Whether the very first *placed* frame animates is
        // decided in `position`, once a selected slot actually resolves.
        position(
            animated: !reduceMotion && !snapFrames && window != nil,
            duration: pressChanged && !selectionChanged ? 0.10 : Self.switchDuration,
            from: selectionChanged ? previous : nil
        )
    }

    private func updateContrast() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selection.layer?.borderWidth = increasedContrast ? 1 : 0
            hover.layer?.borderWidth = increasedContrast ? 1 : 0
            selection.layer?.borderColor = NSColor.labelColor.cgColor
            hover.layer?.borderColor = NSColor.labelColor.cgColor
        }
    }

    /// Converts a slot frame reported in the rail's own SwiftUI coordinate space (top-left origin,
    /// y growing down) into this view's space (bottom-left origin). No window conversion: the glass
    /// is drawn inside the same container, so the two spaces differ only by the y flip.
    private func rect(for id: String) -> NSRect? {
        guard let frame = frames[id], frame.width > 0, frame.height > 0 else { return nil }
        return NSRect(x: frame.minX, y: bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    private func position(animated: Bool, duration: TimeInterval = PanelSlotGlassView.switchDuration,
                          from previous: String? = nil) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard let selectedID = selected, let selectedRect = rect(for: selectedID) else {
            DispatchQueue.main.async { [weak self] in
                self?.selection.alphaValue = 0
                self?.hover.alphaValue = 0
            }
            return
        }
        // The first frame that actually resolves a selected slot is the destination, not a move:
        // draw it without animating. Until this line the flag is still false, so a mount that had no
        // frames yet cannot make the next real frame animate from zero.
        let drawsAnimated = hasPlacedFirstFrame && animated
        hasPlacedFirstFrame = true
        let hoverRect = (hovered ?? pressed).flatMap { rect(for: $0) }
        // The pill covers the whole slot; only its inset changes while pressed, so the row reads as
        // pressed without the glass appearing to jump to the number.
        let selectedInset: CGFloat = pressed == selectedID ? 1.5 : 0
        let target = selectedRect.insetBy(dx: selectedInset, dy: selectedInset)
        let switching = previous.flatMap { $0 != selectedID } ?? false
        // A hover/press update landing mid-stretch must not cut it short.
        if isStretching && !switching { return }
        if switching && drawsAnimated, let previous, let fromRect = rect(for: previous) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                hover.animator().frame = .zero
                hover.animator().alphaValue = 0
            }
            selection.alphaValue = 1
            startStretch(from: fromRect, to: target, duration: duration)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = drawsAnimated ? duration : 0
            selection.animator().frame = target
            selection.animator().alphaValue = 1
            if let hoverRect, hovered != selectedID {
                hover.animator().frame = hoverRect.insetBy(dx: 2, dy: 2)
                hover.animator().alphaValue = 1
            } else {
                hover.animator().alphaValue = 0
            }
        }
    }

    private func startStretch(from fromRect: NSRect, to targetRect: NSRect, duration: TimeInterval) {
        isStretching = true
        generation += 1
        let current = generation
        let span = fromRect.union(targetRect)
        let selectionView = selection
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration * 0.42
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            selectionView.animator().frame = span
        }, completionHandler: { [weak self] in
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration * 0.58
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                selectionView.animator().frame = targetRect
            }, completionHandler: { [weak self] in
                guard let self, self.generation == current else { return }
                self.isStretching = false
            })
        })
    }
}

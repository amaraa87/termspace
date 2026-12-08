import AppKit

/// Where on a pane a dragged tab is dropped. The middle joins that pane's tabs; an edge splits the
/// pane and puts the tab in the new half on that side (as in VS Code).
enum DropZone: Equatable, CaseIterable {
    case center, left, right, top, bottom

    /// How much of each side counts as that side's edge.
    static let edge: CGFloat = 0.25

    /// The zone under `point` in a view with `bounds` (y grows upward, as in AppKit). A corner goes
    /// to the edge the point is nearer to, measured as a share of the pane's width or height.
    static func zone(at point: NSPoint, in bounds: NSRect) -> DropZone {
        guard bounds.width > 0, bounds.height > 0 else { return .center }
        let x = (point.x - bounds.minX) / bounds.width, y = (point.y - bounds.minY) / bounds.height
        let nearest = [(x, DropZone.left), (1 - x, .right), (y, .bottom), (1 - y, .top)].min { $0.0 < $1.0 }!
        return nearest.0 < edge ? nearest.1 : .center
    }

    /// The part of the pane the dropped tab would take: the whole pane, or the half on that side.
    func rect(in bounds: NSRect) -> NSRect {
        switch self {
        case .center: bounds
        case .left: NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
        case .right: NSRect(x: bounds.midX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
        case .bottom: NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height / 2)
        case .top: NSRect(x: bounds.minX, y: bounds.midY, width: bounds.width, height: bounds.height / 2)
        }
    }

    /// Checks of the geometry; the failed ones come back as text (empty = good).
    static func selfCheck() -> [String] {
        var failed: [String] = []
        let b = NSRect(x: 0, y: 0, width: 400, height: 200)
        let cases: [(NSPoint, DropZone)] = [
            (NSPoint(x: 200, y: 100), .center), (NSPoint(x: 10, y: 100), .left), (NSPoint(x: 390, y: 100), .right),
            (NSPoint(x: 200, y: 190), .top), (NSPoint(x: 200, y: 10), .bottom),
            (NSPoint(x: 99, y: 100), .left), (NSPoint(x: 101, y: 100), .center), // the edge is a quarter of the width
            (NSPoint(x: 20, y: 30), .left), (NSPoint(x: 60, y: 10), .bottom),    // corners: the nearer edge, as a share
        ]
        for (p, want) in cases where zone(at: p, in: b) != want { failed.append("\(p) is \(zone(at: p, in: b)), want \(want)") }
        if zone(at: .zero, in: .zero) != .center { failed.append("an empty pane has only a middle") }
        if DropZone.top.rect(in: b) != NSRect(x: 0, y: 100, width: 400, height: 100) || DropZone.left.rect(in: b).width != 200
            || DropZone.center.rect(in: b) != b { failed.append("highlight rectangles") }
        return failed
    }
}

/// The terminal area of a pane group. It takes tab drops and shows where the tab would go.
@MainActor
final class PaneDropView: NSView {
    /// A tab was dropped here: its id and the zone. Returns whether the drop was taken.
    var onDrop: ((UUID, DropZone) -> Bool)?
    /// Whether dropping that tab in that zone would do anything (a pane's only tab can't split its
    /// own pane). Zones that would do nothing show no highlight and refuse the drop.
    var canDrop: ((UUID, DropZone) -> Bool)?
    /// The highlight. It lies above the terminals (which are subviews added later, hence the
    /// zPosition) and never takes a click or a drop itself.
    private let highlight = PassThroughView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes([tabDragType])
        highlight.wantsLayer = true
        highlight.layer?.zPosition = 1
        highlight.layer?.cornerRadius = 4
        highlight.layer?.borderWidth = 1
        highlight.isHidden = true
        addSubview(highlight)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func tabID(_ sender: NSDraggingInfo) -> UUID? {
        sender.draggingPasteboard.string(forType: tabDragType).flatMap(UUID.init(uuidString:))
    }

    /// The zone the drag is over, or nil where a drop would do nothing.
    private func zone(_ sender: NSDraggingInfo) -> DropZone? {
        guard let id = tabID(sender) else { return nil }
        let zone = DropZone.zone(at: convert(sender.draggingLocation, from: nil), in: bounds)
        return canDrop?(id, zone) ?? true ? zone : nil
    }

    private func show(_ zone: DropZone?) {
        guard let zone else { highlight.isHidden = true; return }
        highlight.layer?.backgroundColor = Palette.accent.withAlphaComponent(0.16).cgColor
        highlight.layer?.borderColor = Palette.accent.withAlphaComponent(0.7).cgColor
        highlight.frame = zone.rect(in: bounds).insetBy(dx: 3, dy: 3)
        highlight.isHidden = false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let zone = zone(sender)
        show(zone)
        return zone == nil ? [] : .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { show(nil) }
    override func draggingEnded(_ sender: NSDraggingInfo) { show(nil) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let zone = zone(sender)
        show(nil)
        guard let zone, let id = tabID(sender) else { return false }
        return onDrop?(id, zone) ?? false
    }
}

/// A view that shows something and lets every click and drag through to what is under it.
final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

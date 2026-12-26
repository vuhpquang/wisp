import AppKit

/// Draws the connection points of every node while the connector tool is on,
/// and the line being dragged from one. It sits above the nodes and only takes
/// the clicks that land on a connection point; everything else passes through.
final class SuperNodePortLayer: NSView {
    weak var canvas: SuperNodeCanvasView?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let canvas, canvas.port(at: point) != nil else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard let canvas, let hit = canvas.port(at: canvas.worldPoint(for: event)) else { return }
        canvas.beginLink(from: hit.node, event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        canvas?.updateLink(event: event)
    }

    override func mouseUp(with event: NSEvent) {
        canvas?.endLink(event: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let canvas else { return }
        if canvas.model.connecting {
            // Constant size on screen, whatever the zoom.
            let radius = 4 / canvas.zoom
            for view in canvas.nodeViews where view.item.kind != .group {
                for point in SuperNodeCanvasView.ports(of: view.item.frame) {
                    let dot = NSBezierPath(ovalIn: CGRect(
                        x: point.x - radius, y: point.y - radius,
                        width: radius * 2, height: radius * 2))
                    NSColor(white: 0.08, alpha: 1).setFill()
                    dot.fill()
                    dot.lineWidth = 1.5 / canvas.zoom
                    NSColor(white: 0.95, alpha: 1).setStroke()
                    dot.stroke()
                }
            }
        }
        canvas.drawLinkPreview()
    }
}

extension SuperNodeCanvasView {
    /// Tidies the layout: nodes go into a grid in reading order (top to bottom,
    /// then left to right), starting at the top-left of the group. Groups stay
    /// where they are.
    func autoArrange() {
        let nodes = nodeViews
            .filter { $0.item.kind != .group }
            .sorted { lhs, rhs in
                lhs.item.frame.minY == rhs.item.frame.minY
                    ? lhs.item.frame.minX < rhs.item.frame.minX
                    : lhs.item.frame.minY < rhs.item.frame.minY
            }
        guard !nodes.isEmpty else { return }
        checkpoint("Auto Arrange")

        let start = CGPoint(
            x: nodes.map(\.item.frame.minX).min() ?? 0,
            y: nodes.map(\.item.frame.minY).min() ?? 0)
        let gap: CGFloat = 80
        let columns = max(1, Int(Double(nodes.count).squareRoot().rounded(.up)))
        var x = start.x
        var y = start.y
        var rowHeight: CGFloat = 0
        for (index, node) in nodes.enumerated() {
            if index > 0, index % columns == 0 {
                x = start.x
                y += rowHeight + gap
                rowHeight = 0
            }
            node.item.frame.origin = CGPoint(x: x, y: y)
            x += node.item.frame.width + gap
            rowHeight = max(rowHeight, node.item.frame.height)
        }
        for case let terminal as SuperNodeTerminalView in nodes { layoutSubagentCards(for: terminal) }
        needsDisplay = true
        portLayer.needsDisplay = true
        documentDidChange()
    }
}

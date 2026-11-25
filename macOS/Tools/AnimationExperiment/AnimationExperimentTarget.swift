import AppKit
import Foundation

private final class SyntheticTargetView: NSView {
    private let title = "AX ANIMATION EXPERIMENT"
    private let subtitle = "SYNTHETIC TARGET • NO CHAT CONTENT"

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let bounds = self.bounds.insetBy(dx: 1, dy: 1)
        NSColor(calibratedRed: 0.035, green: 0.055, blue: 0.10, alpha: 1).setFill()
        bounds.fill()

        let outer = NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9)
        NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.98, alpha: 0.95).setStroke()
        outer.lineWidth = 3
        outer.stroke()

        let inner = bounds.insetBy(dx: 14, dy: 14)
        NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.98, alpha: 0.28).setStroke()
        let guide = NSBezierPath(rect: inner)
        guide.lineWidth = 1
        guide.stroke()

        drawCornerMarker(at: NSPoint(x: inner.minX, y: inner.minY), horizontal: 1, vertical: 1)
        drawCornerMarker(at: NSPoint(x: inner.maxX, y: inner.minY), horizontal: -1, vertical: 1)
        drawCornerMarker(at: NSPoint(x: inner.minX, y: inner.maxY), horizontal: 1, vertical: -1)
        drawCornerMarker(at: NSPoint(x: inner.maxX, y: inner.maxY), horizontal: -1, vertical: -1)

        let center = NSPoint(x: inner.midX, y: inner.midY)
        NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.24, alpha: 0.85).setStroke()
        let crosshair = NSBezierPath()
        crosshair.move(to: NSPoint(x: center.x - 11, y: center.y))
        crosshair.line(to: NSPoint(x: center.x + 11, y: center.y))
        crosshair.move(to: NSPoint(x: center.x, y: center.y - 11))
        crosshair.line(to: NSPoint(x: center.x, y: center.y + 11))
        crosshair.lineWidth = 2
        crosshair.stroke()

        drawText(title, at: NSPoint(x: inner.minX + 22, y: inner.minY + 24),
                 font: .boldSystemFont(ofSize: 20), color: .white)
        drawText(subtitle, at: NSPoint(x: inner.minX + 24, y: inner.minY + 58),
                 font: .systemFont(ofSize: 12, weight: .medium),
                 color: NSColor(calibratedWhite: 0.78, alpha: 1))
        drawText("AX POSITION WRITES / CGWINDOW GEOMETRY", at: NSPoint(x: inner.minX + 24, y: inner.maxY - 38),
                 font: .monospacedSystemFont(ofSize: 11, weight: .medium),
                 color: NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.24, alpha: 0.9))

        drawEdgeLabel("TOP", at: NSPoint(x: inner.midX, y: inner.minY - 12), alignment: .center)
        drawEdgeLabel("BOTTOM", at: NSPoint(x: inner.midX, y: inner.maxY + 4), alignment: .center)
        drawEdgeLabel("LEFT", at: NSPoint(x: inner.minX - 6, y: inner.midY), alignment: .right)
        drawEdgeLabel("RIGHT", at: NSPoint(x: inner.maxX + 6, y: inner.midY), alignment: .left)
    }

    private func drawCornerMarker(at point: NSPoint, horizontal: CGFloat, vertical: CGFloat) {
        let length: CGFloat = 22
        let path = NSBezierPath()
        path.move(to: point)
        path.line(to: NSPoint(x: point.x + horizontal * length, y: point.y))
        path.move(to: point)
        path.line(to: NSPoint(x: point.x, y: point.y + vertical * length))
        NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.24, alpha: 0.95).setStroke()
        path.lineWidth = 3
        path.stroke()
    }

    private func drawText(_ value: String, at point: NSPoint, font: NSFont, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        (value as NSString).draw(at: point, withAttributes: attributes)
    }

    private enum EdgeAlignment {
        case left
        case center
        case right
    }

    private func drawEdgeLabel(_ value: String, at point: NSPoint, alignment: EdgeAlignment) {
        let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.60, alpha: 1)
        ]
        let size = (value as NSString).size(withAttributes: attributes)
        let x: CGFloat
        switch alignment {
        case .left:
            x = point.x
        case .center:
            x = point.x - size.width / 2
        case .right:
            x = point.x - size.width
        }
        (value as NSString).draw(at: NSPoint(x: x, y: point.y - size.height / 2), withAttributes: attributes)
    }
}

private final class SyntheticTargetAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 120, y: 120, width: 1440, height: 900)
        let size = NSSize(width: 560, height: 320)
        let origin = NSPoint(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2
        )
        let frame = NSRect(origin: origin, size: size)

        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = AnimationExperimentConstants.targetWindowTitlePrefix
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.animationBehavior = .none
        window.isMovableByWindowBackground = false
        window.contentMinSize = NSSize(width: 460, height: 260)
        let contentView = SyntheticTargetView(frame: .zero)
        contentView.autoresizingMask = [.width, .height]
        window.contentView = contentView
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }
}

private enum TargetHelp {
    static let text = """
    Animation Experiment Target

    This is a synthetic AppKit window used only as an explicitly selected AX target.
    It contains no chat, document, or user content.

    Usage:
      AnimationExperimentTarget --help
      run-target.sh
    """
}

@main
struct AnimationExperimentTargetMain {
    static func main() {
        if CommandLine.arguments.dropFirst().contains("--help") ||
            CommandLine.arguments.dropFirst().contains("-h") {
            print(TargetHelp.text)
            return
        }

        let application = NSApplication.shared
        let delegate = SyntheticTargetAppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }
}

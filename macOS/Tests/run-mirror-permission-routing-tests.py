#!/usr/bin/env python3
"""Compile real gesture, settings owner routing and window-show bodies with stubs.

Run from macOS/: python3 -B Tests/run-mirror-permission-routing-tests.py
No app launch, screen capture or TCC changes are performed.
"""
from pathlib import Path
import subprocess
import tempfile


def function_body(source, signature):
    start = source.index(signature)
    opening = source.index("{", start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[opening + 1:end - 1]


def main():
    sources = Path(__file__).resolve().parents[1] / "Sources/Ledge"
    replacements = {
        "/* GESTURE */": function_body(
            (sources / "WindowSession+Chrome.swift").read_text(),
            "func indicatorOptionClicked()"),
        "/* OWNER_ROUTE */": function_body(
            (sources / "AppDelegate.swift").read_text(),
            "func openInteractionSettings()"),
        "/* SHOW */": function_body(
            (sources / "SettingsWindowController.swift").read_text(),
            "func show(tab: SettingsTab? = nil)"),
    }
    code = r'''
import Foundation

enum SettingsTab { case apps, edge, system }
@MainActor final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var tab: SettingsTab = .apps
}
extension Notification.Name {
    static let ledgeSettingsDidShow = Notification.Name("LedgeSettingsDidShow")
}
@MainActor final class NotificationCenter {
    static let `default` = NotificationCenter()
    var posts = 0
    func post(name: Notification.Name, object: Any?) {
        assert(name == .ledgeSettingsDidShow)
        posts += 1
    }
}
@MainActor enum FrontmostBeforeSettings {
    static var captures = 0
    static func capture() { captures += 1 }
}
struct NSRect {
    init(x: Int, y: Int, width: Int, height: Int) {}
}
struct SettingsView {}
struct NSHostingView<T> { init(rootView: T) {} }
@MainActor final class NSWindow {
    typealias FrameAutosaveName = String
    enum Style { case titled, closable, resizable, fullSizeContentView }
    enum Backing { case buffered }
    static var created: [NSWindow] = []
    var isKeyWindow = false
    var title = ""
    var contentView: Any?
    var isReleasedWhenClosed = false
    var delegate: AnyObject?
    var orders = 0
    init(contentRect: NSRect, styleMask: [Style], backing: Backing, defer: Bool) {
        Self.created.append(self)
    }
    func center() {}
    func setFrameUsingName(_ name: FrameAutosaveName) -> Bool { false }
    @discardableResult func setFrameAutosaveName(_ name: FrameAutosaveName) -> Bool { true }
    func makeKeyAndOrderFront(_ sender: Any?) { isKeyWindow = true; orders += 1 }
}
@MainActor final class Application {
    var delegate: AnyObject?
    var activations = 0
    func activate() { activations += 1 }
}
@MainActor let NSApp = Application()
@MainActor final class SettingsWindowController {
    private static let frameAutosaveName = NSWindow.FrameAutosaveName("LedgeSettingsWindow")
    private var window: NSWindow?
    private var didConfigureAutosave = false
    func show(tab: SettingsTab? = nil) {
/* SHOW */
    }
}
@MainActor final class AppDelegate {
    let settingsWindow = SettingsWindowController()
    func openInteractionSettings() {
/* OWNER_ROUTE */
    }
}
@MainActor enum MirrorPreviewPanel {
    static var authorized = false
    static var checks = 0
    static var isScreenCaptureAuthorized: Bool { checks += 1; return authorized }
}
enum AppLog {
    static func info(_ message: String) {}
    static func warning(_ message: String) {}
}
final class HoverTask {
    var cancellations = 0
    func cancel() { cancellations += 1 }
}
final class Mirror {
    var isPersistent = false
    var isPersistentPending = false
    var hides = 0
    func hide() { hides += 1; isPersistent = false; isPersistentPending = false }
}
enum SnapEdge { case left }
enum Placement { case snapped(SnapEdge), floating }
@MainActor final class WindowSession {
    var isSuspendedForSleep = false
    let hoverTask: HoverTask? = HoverTask()
    let mirror = Mirror()
    let tag = "fixture"
    var placement: Placement = .snapped(.left)
    var pins = 0
    func pinMirrorPreview(edge: SnapEdge) { pins += 1 }
    func indicatorOptionClicked() {
/* GESTURE */
    }
}

@main struct Tests {
    @MainActor static func main() {
        let owner = AppDelegate()
        NSApp.delegate = owner
        let session = WindowSession()
        session.indicatorOptionClicked()
        assert(SettingsNavigation.shared.tab == .edge)
        assert(NSWindow.created.count == 1 && NSApp.activations == 1)
        assert(NotificationCenter.default.posts == 1 && session.pins == 0)
        assert(session.hoverTask?.cancellations == 1)
        let window = NSWindow.created[0]

        // Reuse the same key window and switch from another tab without stealing focus.
        SettingsNavigation.shared.tab = .system
        session.indicatorOptionClicked()
        assert(SettingsNavigation.shared.tab == .edge)
        assert(NSWindow.created.count == 1 && window.orders == 1)
        assert(NSApp.activations == 1 && FrontmostBeforeSettings.captures == 1)
        assert(NotificationCenter.default.posts == 2)

        // Existing non-key window is reused and brought forward.
        window.isKeyWindow = false
        SettingsNavigation.shared.tab = .apps
        session.indicatorOptionClicked()
        assert(SettingsNavigation.shared.tab == .edge)
        assert(NSWindow.created.count == 1 && window.orders == 2)
        assert(NSApp.activations == 2 && FrontmostBeforeSettings.captures == 2)
        let posts = NotificationCenter.default.posts

        // Authorized pin and both unpin paths must run before permission routing.
        MirrorPreviewPanel.authorized = true
        session.indicatorOptionClicked()
        assert(session.pins == 1 && NotificationCenter.default.posts == posts)
        MirrorPreviewPanel.authorized = false
        let checks = MirrorPreviewPanel.checks
        session.mirror.isPersistent = true
        session.indicatorOptionClicked()
        assert(session.mirror.hides == 1 && MirrorPreviewPanel.checks == checks)
        session.mirror.isPersistentPending = true
        session.indicatorOptionClicked()
        assert(session.mirror.hides == 2 && MirrorPreviewPanel.checks == checks)
        assert(NotificationCenter.default.posts == posts)

        // Sleep suspension and authorized non-snapped sessions do nothing.
        session.isSuspendedForSleep = true
        session.indicatorOptionClicked()
        assert(NotificationCenter.default.posts == posts && session.pins == 1)
        session.isSuspendedForSleep = false
        session.placement = .floating
        MirrorPreviewPanel.authorized = true
        session.indicatorOptionClicked()
        assert(NotificationCenter.default.posts == posts && session.pins == 1)
        print("PASS: 7 production gesture/owner/window routing scenarios")
    }
}
'''
    for marker, body in replacements.items():
        code = code.replace(marker, body)
    with tempfile.TemporaryDirectory(prefix="ledge-mirror-routing-") as directory:
        scratch = Path(directory)
        source = scratch / "Tests.swift"
        source.write_text(code)
        executable = scratch / "tests"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                        "-warnings-as-errors", str(source), "-o", str(executable)],
                       check=True)
        subprocess.run([str(executable)], check=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

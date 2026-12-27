// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
@preconcurrency import ApplicationServices
import os

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Access to other apps' windows through the public Accessibility API.
/// Every call is IPC with the owning app, so they run on that app's `queue` and never on the main thread.
enum AXBridge {
    private static let queuesLock = NSLock()
    private static var queues: [pid_t: DispatchQueue] = [:]
    private static let log = Logger(subsystem: "io.github.jsgrrchg.Wobbly", category: "title-bar")

    /// One serial queue per app: calls to the same app keep their order, but a slow app
    /// can't hold up the window the user has just grabbed in another one.
    static func queue(for pid: pid_t) -> DispatchQueue {
        queuesLock.lock()
        defer { queuesLock.unlock() }
        if let queue = queues[pid] { return queue }
        let queue = DispatchQueue(label: "wobbly.ax.\(pid)", qos: .userInteractive)
        queues[pid] = queue
        return queue
    }

    static func queue(for element: AXUIElement) -> DispatchQueue {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return queue(for: pid)
    }

    static func findWindow(_ info: WindowInfo, hitPoint: CGPoint) -> AXUIElement? {
        let app = AXUIElementCreateApplication(info.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)

        var value: CFTypeRef?
        let windows = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success
            ? value as? [AXUIElement] ?? [] : []
        // Exact match: identical frames are common (maximized or tiled windows of the same app on other Spaces).
        if let exact = windows.first(where: { windowID(of: $0) == info.id }) { return exact }

        // Fallback: what the app says is under the cursor can only be on the current Space.
        if let hit = hitTest(info.pid, at: hitPoint, timeout: 0.25),
           let window = role(of: hit) == kAXWindowRole as String ? hit : element(hit, kAXWindowAttribute) {
            return window
        }

        // Last resort: frame match, but only if unambiguous. Guessing would park the wrong window.
        let candidates = windows.filter { frame(of: $0).map { matches($0, info.frame) } ?? false }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// CGWindowID behind an AX window (private, but stable for years and used by yabai, AeroSpace, AltTab…).
    static func windowID(of window: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(window, &id) == .success ? id : nil
    }

    private static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    private static let draggableRoles: Set<String> = [
        kAXWindowRole as String, kAXToolbarRole as String, kAXGroupRole as String, kAXStaticTextRole as String,
        // Plain containers that reach up under the title bar in apps with a sidebar, such as System Settings.
        kAXSplitGroupRole as String, kAXScrollAreaRole as String, kAXLayoutAreaRole as String,
    ]
    /// Electron apps draw their title bar inside the page, so everything there hangs from a web area.
    /// Not used for browsers, where that would be the web page itself.
    private static let electronRoles: Set<String> = ["AXWebArea", "AXHeading"]
    private static var electronApps: [pid_t: Bool] = [:]

    /// If `point` falls on a draggable area of the title bar (not a button, tab or field), returns the
    /// height of that bar. It is inferred from the close button, which macOS centers vertically in it;
    /// windows without a close button (games, borderless windows) are skipped.
    /// Called from the event tap, so it uses a short timeout.
    static func titleBarHeight(_ info: WindowInfo, at point: CGPoint) -> CGFloat? {
        guard let hit = hitTest(info.pid, at: point, timeout: 0.1).map({ limit($0, 0.1) }) else { return nil }
        guard let window = draggableWindow(from: hit, isElectron: isElectron(info.pid)) else {
            log.debug("Not a title bar, hit chain: \(describeChain(from: hit), privacy: .public)")
            return nil
        }
        guard let close = element(window, kAXCloseButtonAttribute).map({ limit($0, 0.1) }),
              let closeFrame = frame(of: close),
              info.frame.contains(CGPoint(x: closeFrame.midX, y: closeFrame.midY)) else {
            log.debug("No usable close button, hit chain: \(describeChain(from: hit), privacy: .public)")
            return nil
        }

        let height = 2 * (closeFrame.midY - info.frame.minY)
        guard height >= 20, height <= 120, point.y - info.frame.minY <= height else { return nil }
        if let control = control(containing: point, in: window) {
            log.debug("Click on \(control, privacy: .public) in the title bar, letting it through")
            return nil
        }
        log.debug("Title bar drag, hit chain: \(describeChain(from: hit), privacy: .public)")
        return height
    }

    /// Walks up from `hit` to its window and returns it only if every element on the way is draggable.
    /// The hit test returns the deepest element, which is often plain text or a group inside a control:
    /// the title of a Chromium tab is an `AXStaticText` whose parent is the tab itself (`AXRadioButton`).
    private static func draggableWindow(from hit: AXUIElement, isElectron: Bool) -> AXUIElement? {
        var current = hit
        // Pages nest far deeper than native windows.
        for _ in 0..<(isElectron ? 40 : 12) {
            guard let role = role(of: current),
                  draggableRoles.contains(role) || (isElectron && electronRoles.contains(role)) else { return nil }
            if role == kAXWindowRole as String { return current }
            guard let parent = element(current, kAXParentAttribute) else { return nil }
            current = limit(parent, 0.1)
        }
        return nil
    }

    /// Whether the app is built with Electron, judged by the framework in its bundle. Checked once per process.
    private static func isElectron(_ pid: pid_t) -> Bool {
        queuesLock.lock()
        let known = electronApps[pid]
        queuesLock.unlock()
        if let known { return known }
        let framework = NSRunningApplication(processIdentifier: pid)?.bundleURL?
            .appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let result = framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        queuesLock.lock()
        electronApps[pid] = result
        queuesLock.unlock()
        return result
    }

    private static let controlRoles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXTextField", "AXPopUpButton", "AXMenuButton", "AXTab",
        "AXTextArea", "AXComboBox", "AXLink", "AXSlider",
    ]
    private static let controlSubroles: Set<String> = ["AXTabButton"]

    /// Some apps (Brave, for one) report the spot under a tab as a plain group whose ancestors are groups
    /// too, so walking up from the hit never meets the tab. This looks down from the window instead, only
    /// into elements that contain the point, and finds any control (tab, button, field) under it.
    /// Returns its role, or nil if the point is on empty title bar.
    private static func control(containing point: CGPoint, in window: AXUIElement) -> String? {
        var level = [window]
        var visited = 0
        for _ in 0..<10 {
            var next: [AXUIElement] = []
            for parent in level {
                for child in children(of: parent) {
                    visited += 1
                    guard visited <= 400 else { return nil }
                    let child = limit(child, 0.1)
                    let details = summary(of: child)
                    guard let frame = details.frame, frame.contains(point) else { continue }
                    if let role = details.role, controlRoles.contains(role) { return role }
                    if let subrole = details.subrole, controlSubroles.contains(subrole) { return subrole }
                    next.append(child)
                }
            }
            guard !next.isEmpty else { return nil }
            level = next
        }
        return nil
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    /// Role, subrole and frame in a single round trip to the app.
    private static func summary(of element: AXUIElement) -> (role: String?, subrole: String?, frame: CGRect?) {
        var values: CFArray?
        let names = ["AXRole", "AXSubrole", "AXPosition", "AXSize"] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let array = values as? [AnyObject], array.count == 4 else { return (nil, nil, nil) }
        var frame: CGRect?
        if CFGetTypeID(array[2]) == AXValueGetTypeID(), CFGetTypeID(array[3]) == AXValueGetTypeID() {
            var origin = CGPoint.zero, size = CGSize.zero
            if AXValueGetValue(array[2] as! AXValue, .cgPoint, &origin), AXValueGetValue(array[3] as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: origin, size: size)
            }
        }
        return (array[0] as? String, array[1] as? String, frame)
    }

    /// "AXGroup > AXGroup(AXTabButton) > AXWindow", for the debug log.
    private static func describeChain(from hit: AXUIElement) -> String {
        var parts: [String] = []
        var current: AXUIElement? = hit
        for _ in 0..<40 {
            guard let element = current else { break }
            let details = summary(of: element)
            parts.append((details.role ?? "?") + (details.subrole.map { "(\($0))" } ?? ""))
            if details.role == "AXWindow" { break }
            current = self.element(element, kAXParentAttribute).map { limit($0, 0.1) }
        }
        return parts.joined(separator: " > ")
    }

    /// Asks the owning app rather than the system-wide element, so transparent layers from other apps
    /// (screen recorders, for example) don't get in the way. `WindowLocator` has already checked that
    /// the window is frontmost.
    private static func hitTest(_ pid: pid_t, at point: CGPoint, timeout: Float) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
    }

    /// Elements obtained from another one don't inherit its messaging timeout: without this, a busy app
    /// could block the event tap for the system default of several seconds. Only for queries: windows
    /// that will be moved keep the default so a slow app still gets the move.
    private static func limit(_ element: AXUIElement, _ timeout: Float) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    static func frame(of window: AXUIElement) -> CGRect? {
        guard let origin = point(window, kAXPositionAttribute), let size = size(window) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    static func setPosition(_ window: AXUIElement, _ point: CGPoint) {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }

    static func isFullScreen(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    static func raise(_ window: AXUIElement, pid: pid_t) {
        // Make it the app's main window first, so activating the app doesn't jump to a Space with another of its windows.
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func point(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    private static func size(_ element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }
}

/// Moves a window along with the mouse, keeping only the latest requested position
/// so dozens of AX calls don't pile up if the app is slow to respond.
final class CoalescingMover {
    private let lock = NSLock()
    private var pending: (AXUIElement, CGPoint)?
    private var scheduled = false

    func move(_ window: AXUIElement, to point: CGPoint) {
        lock.lock()
        pending = (window, point)
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        guard needsSchedule else { return }

        AXBridge.queue(for: window).async { [self] in
            lock.lock()
            let job = pending
            pending = nil
            scheduled = false
            lock.unlock()
            if let (window, point) = job { AXBridge.setPosition(window, point) }
        }
    }
}

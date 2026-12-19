// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Edge snapping during a wobbly drag. Wobbly swallows the drag, so window managers such as Rectangle never
// see it and can't show their footprint or snap. Wobbly shows its own footprint instead and, on release, asks
// Rectangle (through its URL scheme) to apply the layout, so Rectangle's gaps and settings still apply.

import AppKit

enum SnapZone: String {
    case leftHalf = "left-half", rightHalf = "right-half", maximize
    case topLeft = "top-left", topRight = "top-right", bottomLeft = "bottom-left", bottomRight = "bottom-right"

    private static let edge: CGFloat = 5
    private static let corner: CGFloat = 30

    /// Zone under the cursor, in CoreGraphics coordinates (Y down).
    static func at(_ point: CGPoint) -> (SnapZone, NSScreen)? {
        guard let screen = NSScreen.containing(cgPoint: point) else { return nil }
        let f = screen.cgFrame
        let left = point.x <= f.minX + edge, right = point.x >= f.maxX - edge - 1
        let top = point.y <= f.minY + edge, bottom = point.y >= f.maxY - edge - 1
        let nearTop = point.y <= f.minY + corner, nearBottom = point.y >= f.maxY - corner
        let nearLeft = point.x <= f.minX + corner, nearRight = point.x >= f.maxX - corner
        let zone: SnapZone?
        if (left && nearTop) || (top && nearLeft) { zone = .topLeft }
        else if (right && nearTop) || (top && nearRight) { zone = .topRight }
        else if (left && nearBottom) || (bottom && nearLeft) { zone = .bottomLeft }
        else if (right && nearBottom) || (bottom && nearRight) { zone = .bottomRight }
        else if left { zone = .leftHalf }
        else if right { zone = .rightHalf }
        else if top { zone = .maximize }
        else { zone = nil }
        return zone.map { ($0, screen) }
    }

    /// Footprint rectangle in CoreGraphics coordinates.
    func frame(on screen: NSScreen) -> CGRect {
        let v = screen.cgVisibleFrame
        let w = v.width / 2, h = v.height / 2
        switch self {
        case .leftHalf: return CGRect(x: v.minX, y: v.minY, width: w, height: v.height)
        case .rightHalf: return CGRect(x: v.midX, y: v.minY, width: w, height: v.height)
        case .maximize: return v
        case .topLeft: return CGRect(x: v.minX, y: v.minY, width: w, height: h)
        case .topRight: return CGRect(x: v.midX, y: v.minY, width: w, height: h)
        case .bottomLeft: return CGRect(x: v.minX, y: v.midY, width: w, height: h)
        case .bottomRight: return CGRect(x: v.midX, y: v.midY, width: w, height: h)
        }
    }

    private var url: URL? { URL(string: "rectangle://execute-action?name=\(rawValue)") }

    /// Asks Rectangle to apply this layout to the frontmost window. Returns false if Rectangle isn't installed.
    @MainActor @discardableResult
    func applyWithRectangle() -> Bool {
        guard let url, Rectangle.isInstalled else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(url, configuration: config)
        return true
    }
}

enum Rectangle {
    /// Whether an app handling the rectangle:// URL scheme is installed.
    static var isInstalled: Bool {
        guard let url = URL(string: "rectangle://execute-action?name=maximize") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
    }
}

/// Translucent rounded rectangle showing where the window will snap. Click-through.
@MainActor
final class SnapFootprint {
    private var panel: NSPanel?
    private(set) var zone: SnapZone?

    func show(_ zone: SnapZone, on screen: NSScreen) {
        guard zone != self.zone || panel == nil else { return }
        self.zone = zone
        let cg = zone.frame(on: screen).insetBy(dx: 6, dy: 6)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let rect = NSRect(x: cg.minX, y: primaryHeight - cg.maxY, width: cg.width, height: cg.height)
        let panel = self.panel ?? makePanel()
        panel.setFrame(rect, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        zone = nil
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // Below Wobbly's jelly overlay so the window stays drawn on top of the footprint.
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 12
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        panel.contentView = view
        return panel
    }
}

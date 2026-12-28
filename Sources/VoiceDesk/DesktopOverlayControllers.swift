import AppKit
import CoreGraphics
import SwiftUI
import VoiceDeskCore

/// Full-screen transparent click-through highlight overlay (`ignoresMouseEvents = true`, `.floating`).
/// Draws a rounded highlight frame around the target control during `executing` (accent blue)
/// and `awaitingConfirmation` (vivid amber) without ever stealing focus or blocking user clicks.
@MainActor
final class HighlightOverlayController {
    private var window: NSWindow?
    private var canvasView: HighlightCanvasView?

    func show(targetFrameQuartz: CGRect, isAmber: Bool) {
        guard !targetFrameQuartz.isNull,
              !targetFrameQuartz.isInfinite,
              targetFrameQuartz.origin.x.isFinite,
              targetFrameQuartz.origin.y.isFinite,
              targetFrameQuartz.size.width.isFinite,
              targetFrameQuartz.size.height.isFinite,
              targetFrameQuartz.size.width >= 1,
              targetFrameQuartz.size.height >= 1 else {
            hide()
            return
        }
        let targetScreen = Self.screenContaining(quartzRect: targetFrameQuartz) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }

        let primaryHeight = Self.primaryDisplayHeight()
        // Convert Quartz global top-left rect -> Cocoa global bottom-left rect -> screen-local coordinates.
        let cocoaGlobalY = primaryHeight - targetFrameQuartz.origin.y - targetFrameQuartz.size.height
        let localRect = CGRect(
            x: targetFrameQuartz.origin.x - screen.frame.origin.x,
            y: cocoaGlobalY - screen.frame.origin.y,
            width: targetFrameQuartz.size.width,
            height: targetFrameQuartz.size.height
        )

        if window == nil {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.level = .floating
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

            let view = HighlightCanvasView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.autoresizingMask = [.width, .height]
            win.contentView = view
            self.window = win
            self.canvasView = view
        }

        guard let win = window, let view = canvasView else { return }
        if win.frame != screen.frame {
            win.setFrame(screen.frame, display: false)
        }
        view.highlightRect = localRect
        view.isAmber = isAmber
        view.needsDisplay = true
        win.orderFrontRegardless()
    }

    func hide() {
        canvasView?.highlightRect = nil
        window?.orderOut(nil)
    }

    private static func primaryDisplayHeight() -> CGFloat {
        // Quartz global origin (0,0) is top-left of the primary display (the screen with frame.origin == .zero in Cocoa).
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 900
    }

    private static func screenContaining(quartzRect: CGRect) -> NSScreen? {
        let primaryHeight = primaryDisplayHeight()
        let cocoaCenter = CGPoint(
            x: quartzRect.midX,
            y: primaryHeight - quartzRect.midY
        )
        return NSScreen.screens.first(where: { $0.frame.contains(cocoaCenter) })
    }

    private final class HighlightCanvasView: NSView {
        var highlightRect: CGRect?
        var isAmber: Bool = false

        override func draw(_ dirtyRect: NSRect) {
            NSColor.clear.setFill()
            dirtyRect.fill()

            guard let rect = highlightRect, rect.width > 1, rect.height > 1 else { return }
            let padded = rect.insetBy(dx: -3, dy: -3)
            let path = NSBezierPath(roundedRect: padded, xRadius: 8, yRadius: 8)
            path.lineWidth = isAmber ? 3.5 : 2.5

            let strokeColor: NSColor = isAmber
                ? NSColor.systemOrange
                : NSColor.controlAccentColor
            let fillColor: NSColor = isAmber
                ? NSColor.systemOrange.withAlphaComponent(0.14)
                : NSColor.controlAccentColor.withAlphaComponent(0.08)

            fillColor.setFill()
            path.fill()
            strokeColor.setStroke()
            path.stroke()
        }
    }
}

/// Top-center non-activating floating Capsule HUD panel (`NSPanel` + `.nonactivatingPanel` + `.floating`).
/// Appears safely below the menu bar / Notch on the active (mouse) screen and NEVER steals focus from the user's app.
@MainActor
final class CapsuleHUDController {
    private var panel: NonActivatingCapsulePanel?
    private var hostingView: NSHostingView<AnyView>?

    private final class NonActivatingCapsulePanel: NSPanel {
        var allowKeyForInput: Bool = false
        override var canBecomeKey: Bool { allowKeyForInput }
        override var canBecomeMain: Bool { false }
    }

    func show<Content: View>(
        rootView: Content,
        preferredSize: CGSize,
        allowKeyForInput: Bool = false
    ) {
        if panel == nil {
            let p = NonActivatingCapsulePanel(
                contentRect: NSRect(origin: .zero, size: preferredSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            self.panel = p
        }

        guard let p = panel else { return }
        p.allowKeyForInput = allowKeyForInput

        let wrapped = AnyView(rootView)
        if let hosting = hostingView {
            hosting.rootView = wrapped
        } else {
            let hosting = NSHostingView(rootView: wrapped)
            hosting.wantsLayer = true
            hosting.layer?.backgroundColor = NSColor.clear.cgColor
            p.contentView = hosting
            self.hostingView = hosting
        }

        let targetFrame = topCenterFrame(size: preferredSize)
        if p.isVisible {
            p.setFrame(targetFrame, display: true, animate: true)
        } else {
            p.setFrame(targetFrame, display: true, animate: false)
            p.orderFrontRegardless()
        }

        if allowKeyForInput {
            p.makeKey()
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }

    var currentFrame: CGRect? {
        guard let p = panel, p.isVisible else { return nil }
        return p.frame
    }

    /// Returns `true` if the current global mouse location is inside the right-side cancel drop zone of the visible capsule.
    func isMouseInCancelZone() -> Bool {
        guard let p = panel, p.isVisible else { return false }
        let mouse = NSEvent.mouseLocation
        let frame = p.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        let zoneWidth = min(92.0, max(48.0, frame.width * 0.25))
        let cancelZone = CGRect(
            x: frame.maxX - zoneWidth,
            y: frame.minY - 8,
            width: zoneWidth + 8,
            height: frame.height + 16
        )
        return cancelZone.contains(mouse)
    }

    /// Computes top-center position on the screen containing the mouse cursor (falling back to main screen),
    /// strictly inside `visibleFrame` so it automatically clears the menu bar and MacBook Notch safe area.
    private func topCenterFrame(size: CGSize) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let vis = screen?.visibleFrame else {
            return NSRect(x: 400, y: 760, width: size.width, height: size.height)
        }
        let x = (vis.midX - size.width / 2.0).rounded()
        let y = (vis.maxY - size.height - 12.0).rounded()
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }
}

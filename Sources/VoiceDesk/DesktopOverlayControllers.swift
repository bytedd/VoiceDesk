import AppKit
import CoreGraphics
import QuartzCore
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

/// Full-screen transparent click-through Tutor annotation overlay (`ignoresMouseEvents = true`, `.floating`).
/// Renders directional pointer arrows, pulsing rings, or callout boxes with high-contrast label pills (`mcp__skydive__annotate`).
@MainActor
final class AnnotationOverlayController {
    private var window: NSWindow?
    private var canvasView: AnnotationCanvasView?
    private var dismissTimer: Timer?
    private var trackingTimer: Timer?
    private var activeAnnotationId: String?
    private var trackedWindowId: Int?
    private var trackedInitialWindowFrame: CGRect?

    func show(_ annotation: ScreenAnnotationState) {
        let targetFrameQuartz = annotation.targetFrame.cgRect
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
            win.level = .statusBar
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

            let view = AnnotationCanvasView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.autoresizingMask = [.width, .height]
            win.contentView = view
            self.window = win
            self.canvasView = view
        }

        guard let win = window, let view = canvasView else { return }
        if win.frame != screen.frame {
            win.setFrame(screen.frame, display: false)
        }
        view.configure(
            targetRect: localRect,
            label: annotation.label,
            style: annotation.style,
            color: annotation.color,
            animatePulse: true
        )
        win.orderFrontRegardless()

        activeAnnotationId = annotation.annotationId
        trackedWindowId = annotation.targetWindowId
        trackedInitialWindowFrame = annotation.targetWindowFrame?.cgRect

        dismissTimer?.invalidate()
        let expectedId = annotation.annotationId
        let seconds = max(1.0, min(30.0, Double(annotation.durationMs) / 1000.0))
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeAnnotationId == expectedId else { return }
                self.hide()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer = timer

        trackingTimer?.invalidate()
        trackingTimer = nil
        if let wid = annotation.targetWindowId, let initialFrame = annotation.targetWindowFrame?.cgRect {
            let track = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.activeAnnotationId == expectedId else { return }
                    guard let current = AXProbe.windowBounds(windowId: wid) else {
                        self.hide()
                        return
                    }
                    let dx = abs(current.origin.x - initialFrame.origin.x)
                    let dy = abs(current.origin.y - initialFrame.origin.y)
                    let dw = abs(current.size.width - initialFrame.size.width)
                    let dh = abs(current.size.height - initialFrame.size.height)
                    if max(max(dx, dy), max(dw, dh)) > 24.0 {
                        self.hide()
                    }
                }
            }
            RunLoop.main.add(track, forMode: .common)
            trackingTimer = track
        }
    }

    func hide() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        trackingTimer?.invalidate()
        trackingTimer = nil
        activeAnnotationId = nil
        trackedWindowId = nil
        trackedInitialWindowFrame = nil
        canvasView?.clear()
        window?.orderOut(nil)
    }

    /// Creates a standalone view for deterministic light/dark snapshot verification.
    static func makeSnapshotPreviewView(
        canvasSize: CGSize = CGSize(width: 440, height: 180),
        targetRect: CGRect = CGRect(x: 268, y: 86, width: 120, height: 36),
        label: String = "点这里切换执行模型",
        style: AnnotationStyle = .arrow,
        color: AnnotationColor = .accent
    ) -> NSView {
        let view = AnnotationCanvasView(frame: CGRect(origin: .zero, size: canvasSize))
        view.configure(targetRect: targetRect, label: label, style: style, color: color, animatePulse: false)
        return view
    }

    private static func primaryDisplayHeight() -> CGFloat {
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

    private final class AnnotationCanvasView: NSView {
        private var targetRect: CGRect?
        private var label: String?
        private var style: AnnotationStyle = .arrow
        private var colorTheme: AnnotationColor = .accent
        private var pulseLayer: CAShapeLayer?

        func configure(
            targetRect: CGRect,
            label: String?,
            style: AnnotationStyle,
            color: AnnotationColor,
            animatePulse: Bool = false
        ) {
            self.targetRect = targetRect
            self.label = label
            self.style = style
            self.colorTheme = color
            self.needsDisplay = true
            updatePulseLayer(targetRect: targetRect, animate: animatePulse)
        }

        func clear() {
            self.targetRect = nil
            self.label = nil
            pulseLayer?.removeFromSuperlayer()
            pulseLayer = nil
            self.needsDisplay = true
        }

        private func updatePulseLayer(targetRect: CGRect, animate: Bool) {
            pulseLayer?.removeFromSuperlayer()
            pulseLayer = nil
            guard animate else { return }
            wantsLayer = true
            guard let rootLayer = layer else { return }

            let padded = targetRect.insetBy(dx: -8, dy: -8)
            let radius = min(14, min(padded.width, padded.height) * 0.34)
            let ring = CAShapeLayer()
            ring.frame = padded
            ring.path = CGPath(roundedRect: CGRect(origin: .zero, size: padded.size), cornerWidth: radius, cornerHeight: radius, transform: nil)
            ring.fillColor = NSColor.clear.cgColor
            ring.strokeColor = resolvedStrokeColor.withAlphaComponent(0.65).cgColor
            ring.lineWidth = 2.5

            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = 1.0
            scaleAnim.toValue = 1.12
            let opacityAnim = CABasicAnimation(keyPath: "opacity")
            opacityAnim.fromValue = 0.72
            opacityAnim.toValue = 0.0

            let group = CAAnimationGroup()
            group.animations = [scaleAnim, opacityAnim]
            group.duration = 1.35
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(group, forKey: "voicedesk.annotation.pulse")

            rootLayer.addSublayer(ring)
            pulseLayer = ring
        }

        private var resolvedStrokeColor: NSColor {
            switch colorTheme {
            case .accent: return NSColor.controlAccentColor
            case .amber: return NSColor.systemOrange
            case .green: return NSColor.systemGreen
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.clear.setFill()
            dirtyRect.fill()

            guard let rect = targetRect, rect.width >= 1, rect.height >= 1 else { return }
            let stroke = resolvedStrokeColor
            let padded = rect.insetBy(dx: -5, dy: -5)

            // 1. Target highlight frame / pulsing double halo ring
            switch style {
            case .ring:
                let outer = padded.insetBy(dx: -6, dy: -6)
                let outerRadius = min(16, min(outer.width, outer.height) * 0.35)
                let outerPath = NSBezierPath(roundedRect: outer, xRadius: outerRadius, yRadius: outerRadius)
                outerPath.lineWidth = 2.0
                stroke.withAlphaComponent(0.32).setStroke()
                outerPath.stroke()

                let innerRadius = min(12, min(padded.width, padded.height) * 0.32)
                let innerPath = NSBezierPath(roundedRect: padded, xRadius: innerRadius, yRadius: innerRadius)
                innerPath.lineWidth = 3.2
                stroke.withAlphaComponent(0.12).setFill()
                innerPath.fill()
                stroke.setStroke()
                innerPath.stroke()

            case .box, .arrow:
                let radius = min(10, min(padded.width, padded.height) * 0.28)
                let boxPath = NSBezierPath(roundedRect: padded, xRadius: radius, yRadius: radius)
                boxPath.lineWidth = 3.0
                stroke.withAlphaComponent(0.10).setFill()
                boxPath.fill()
                stroke.setStroke()
                boxPath.stroke()
            }

            // 2. Choose best placement direction with most room on canvas (prefer left/below/above/right)
            let spaceLeft = padded.minX - bounds.minX
            let spaceRight = bounds.maxX - padded.maxX
            let spaceBottom = padded.minY - bounds.minY
            let spaceTop = bounds.maxY - padded.maxY

            enum Placement { case bottom, top, left, right }
            let placement: Placement = {
                if spaceBottom >= 72 { return .bottom }
                if spaceLeft >= 180 { return .left }
                if spaceTop >= 72 { return .top }
                if spaceRight >= 180 { return .right }
                return spaceBottom >= spaceTop ? .bottom : .top
            }()

            var anchorTail = CGPoint(x: padded.midX, y: padded.minY - 12)
            if style == .arrow {
                let tip: CGPoint
                let tail: CGPoint
                let shaftLen: CGFloat = 36
                switch placement {
                case .bottom:
                    tip = CGPoint(x: padded.midX, y: padded.minY - 4)
                    tail = CGPoint(x: padded.midX, y: tip.y - shaftLen)
                case .top:
                    tip = CGPoint(x: padded.midX, y: padded.maxY + 4)
                    tail = CGPoint(x: padded.midX, y: tip.y + shaftLen)
                case .left:
                    tip = CGPoint(x: padded.minX - 4, y: padded.midY)
                    tail = CGPoint(x: tip.x - shaftLen, y: padded.midY)
                case .right:
                    tip = CGPoint(x: padded.maxX + 4, y: padded.midY)
                    tail = CGPoint(x: tip.x + shaftLen, y: padded.midY)
                }
                anchorTail = tail
                drawArrow(from: tail, to: tip, color: stroke)
            } else {
                switch placement {
                case .bottom: anchorTail = CGPoint(x: padded.midX, y: padded.minY - 10)
                case .top: anchorTail = CGPoint(x: padded.midX, y: padded.maxY + 10)
                case .left: anchorTail = CGPoint(x: padded.minX - 10, y: padded.midY)
                case .right: anchorTail = CGPoint(x: padded.maxX + 10, y: padded.midY)
                }
            }

            // 3. High-contrast floating callout label pill
            if let text = label, !text.isEmpty {
                drawCalloutPill(text: text, near: anchorTail, placement: String(describing: placement), accent: stroke)
            }
        }

        private func drawArrow(from tail: CGPoint, to tip: CGPoint, color: NSColor) {
            let angle = atan2(tip.y - tail.y, tip.x - tail.x)
            let headLength: CGFloat = 13
            let headAngle: CGFloat = .pi / 6

            let shaft = NSBezierPath()
            shaft.lineWidth = 3.2
            shaft.lineCapStyle = .round
            shaft.move(to: tail)
            shaft.line(to: tip)
            color.setStroke()
            shaft.stroke()

            let head = NSBezierPath()
            head.lineWidth = 3.2
            head.lineCapStyle = .round
            head.lineJoinStyle = .round
            let p1 = CGPoint(
                x: tip.x - headLength * cos(angle - headAngle),
                y: tip.y - headLength * sin(angle - headAngle)
            )
            let p2 = CGPoint(
                x: tip.x - headLength * cos(angle + headAngle),
                y: tip.y - headLength * sin(angle + headAngle)
            )
            head.move(to: p1)
            head.line(to: tip)
            head.line(to: p2)
            head.stroke()
        }

        private func drawCalloutPill(text: String, near anchor: CGPoint, placement: String, accent: NSColor) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let textSize = attrStr.size()
            let padX: CGFloat = 12
            let padY: CGFloat = 6
            let pillW = min(bounds.width - 16, ceil(textSize.width) + padX * 2)
            let pillH = ceil(textSize.height) + padY * 2

            var originX = anchor.x - pillW / 2
            var originY = anchor.y - pillH / 2
            switch placement {
            case "bottom":
                originY = anchor.y - pillH - 4
            case "top":
                originY = anchor.y + 4
            case "left":
                originX = anchor.x - pillW - 6
            case "right":
                originX = anchor.x + 6
            default:
                break
            }

            originX = max(bounds.minX + 8, min(bounds.maxX - pillW - 8, originX))
            originY = max(bounds.minY + 8, min(bounds.maxY - pillH - 8, originY))

            let pillRect = CGRect(x: originX, y: originY, width: pillW, height: pillH)
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
            NSColor(calibratedWhite: 0.10, alpha: 0.90).setFill()
            pillPath.fill()
            pillPath.lineWidth = 1.5
            accent.withAlphaComponent(0.85).setStroke()
            pillPath.stroke()

            let drawRect = CGRect(
                x: pillRect.minX + padX,
                y: pillRect.minY + padY,
                width: pillW - padX * 2,
                height: ceil(textSize.height)
            )
            attrStr.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

/// Top-center non-activating floating Capsule HUD panel (`NSPanel` + `.nonactivatingPanel` + `.floating`).
/// Appears safely below the menu bar / Notch on the active (mouse) screen and NEVER steals focus from the user's app.
@MainActor
final class CapsuleHUDController {
    private var panel: NonActivatingCapsulePanel?
    private var hostingView: NSHostingView<AnyView>?
    private var moveObserver: NSObjectProtocol?
    private var isProgrammaticFrameUpdate: Bool = false
    /// Screen number (`NSScreenNumber`) where the capsule is currently anchored so dual-monitor cursor movement never teleports it.
    private var anchoredScreenNumber: NSNumber?
    /// Optional user-dragged top-center anchor point relative to the anchored screen's `visibleFrame.origin`.
    private var userDraggedTopCenterOffset: CGPoint?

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
            p.level = .statusBar
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            self.panel = p

            moveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification,
                object: p,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recordUserDragPosition()
                }
            }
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

        let targetFrame = anchoredFrame(size: preferredSize, preserveExistingScreen: p.isVisible || anchoredScreenNumber != nil)
        isProgrammaticFrameUpdate = true
        if p.isVisible {
            p.setFrame(targetFrame, display: true, animate: true)
        } else {
            p.setFrame(targetFrame, display: true, animate: false)
            p.orderFrontRegardless()
        }
        isProgrammaticFrameUpdate = false

        if allowKeyForInput {
            p.makeKey()
        }
    }

    /// Smoothly updates the visible panel size around its current anchor without resetting SwiftUI view identity.
    func resize(to preferredSize: CGSize, allowKeyForInput: Bool) {
        guard let p = panel, p.isVisible else { return }
        p.allowKeyForInput = allowKeyForInput
        let targetFrame = anchoredFrame(size: preferredSize, preserveExistingScreen: true)
        if p.frame != targetFrame {
            isProgrammaticFrameUpdate = true
            p.setFrame(targetFrame, display: true, animate: true)
            isProgrammaticFrameUpdate = false
        }
        if allowKeyForInput {
            p.makeKey()
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }

    /// Resets any custom user drag position and re-anchors the capsule to top-center of the current screen.
    func resetPosition() {
        userDraggedTopCenterOffset = nil
        anchoredScreenNumber = nil
        guard let p = panel, p.isVisible else { return }
        let targetFrame = anchoredFrame(size: p.frame.size, preserveExistingScreen: false)
        isProgrammaticFrameUpdate = true
        p.setFrame(targetFrame, display: true, animate: true)
        isProgrammaticFrameUpdate = false
    }

    /// Called when macOS display arrangement changes so the capsule stays cleanly inside visible bounds.
    func handleScreenParametersChanged() {
        guard let p = panel, p.isVisible else { return }
        let targetFrame = anchoredFrame(size: p.frame.size, preserveExistingScreen: true)
        isProgrammaticFrameUpdate = true
        p.setFrame(targetFrame, display: true, animate: false)
        isProgrammaticFrameUpdate = false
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

    private func recordUserDragPosition() {
        guard !isProgrammaticFrameUpdate, let p = panel, p.isVisible else { return }
        let center = CGPoint(x: p.frame.midX, y: p.frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? p.screen else { return }
        anchoredScreenNumber = Self.screenNumber(for: screen)
        let vis = screen.visibleFrame
        userDraggedTopCenterOffset = CGPoint(
            x: p.frame.midX - vis.origin.x,
            y: p.frame.maxY - vis.origin.y
        )
    }

    private static func screenNumber(for screen: NSScreen) -> NSNumber? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    }

    /// Computes capsule frame locked to its anchored display (preventing dual-monitor cursor teleporting)
    /// while respecting any user drag offset and clamping safely inside `visibleFrame`.
    private func anchoredFrame(size: CGSize, preserveExistingScreen: Bool) -> NSRect {
        let screen: NSScreen?
        if preserveExistingScreen,
           let anchored = anchoredScreenNumber,
           let matched = NSScreen.screens.first(where: { Self.screenNumber(for: $0) == anchored }) {
            screen = matched
        } else {
            let mouse = NSEvent.mouseLocation
            screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            if let screen {
                anchoredScreenNumber = Self.screenNumber(for: screen)
            }
        }
        guard let vis = screen?.visibleFrame else {
            return NSRect(x: 400, y: 760, width: size.width, height: size.height)
        }

        let desiredX: CGFloat
        let desiredY: CGFloat
        if let custom = userDraggedTopCenterOffset {
            desiredX = vis.origin.x + custom.x - size.width / 2.0
            desiredY = vis.origin.y + custom.y - size.height
        } else {
            desiredX = vis.midX - size.width / 2.0
            desiredY = vis.maxY - size.height - 12.0
        }

        let minX = vis.minX + 8.0
        let maxX = max(minX, vis.maxX - size.width - 8.0)
        let minY = vis.minY + 8.0
        let maxY = max(minY, vis.maxY - size.height - 8.0)
        let clampedX = min(max(desiredX, minX), maxX).rounded()
        let clampedY = min(max(desiredY, minY), maxY).rounded()
        return NSRect(x: clampedX, y: clampedY, width: size.width, height: size.height)
    }
}

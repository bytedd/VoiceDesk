import AppKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision
import os

public struct OCRTextLine: Sendable, Codable, Equatable {
    public let text: String
    public let confidence: Double
    /// Normalized bounding box `[x, y, width, height]` in Vision coordinates (bottom-left origin, 0..1).
    public let box: [Double]

    public init(text: String, confidence: Double, box: [Double]) {
        self.text = text
        self.confidence = confidence
        self.box = box
    }
}

public struct CroppedRegionPayload: Sendable, Codable, Equatable {
    public let mimeType: String
    public let width: Int
    public let height: Int
    public let byteCount: Int
    public let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type"
        case width
        case height
        case byteCount = "byte_count"
        case dataBase64 = "data_base64"
    }
}

/// Phase 3 visual handle (`v1..vN` from local OCR, `g1..g16` from SoM grid) bound to `(scope, rev, windowFrameSnapshot)`.
public struct VisualHandleRecord: Sendable, Codable, Equatable {
    public let vref: String
    public let scope: String
    public let rev: Int
    public let text: String
    /// Vision normalized rect `[x, y, width, height]` (bottom-left origin, 0..1) relative to the captured region.
    public let normalizedBox: [Double]
    /// Quartz global top-left window frame snapshot at capture time (points, Retina-independent).
    public let windowFrameSnapshot: OverlayRect
    /// Quartz global top-left region frame snapshot (equals `windowFrameSnapshot` when capturing the full window).
    public let regionFrameSnapshot: OverlayRect
    public let source: String // "ocr" | "som_grid"

    public init(
        vref: String,
        scope: String,
        rev: Int,
        text: String,
        normalizedBox: [Double],
        windowFrameSnapshot: OverlayRect,
        regionFrameSnapshot: OverlayRect? = nil,
        source: String
    ) {
        self.vref = vref
        self.scope = scope
        self.rev = rev
        self.text = text
        self.normalizedBox = normalizedBox
        self.windowFrameSnapshot = windowFrameSnapshot
        self.regionFrameSnapshot = regionFrameSnapshot ?? windowFrameSnapshot
        self.source = source
    }
}

/// Thread-safe store for Phase 3 visual handles (`vref`), strictly bound to `(scope, rev)`.
public final class VisualHandleStore: Sendable {
    private struct State: Sendable {
        var byScope: [String: [String: VisualHandleRecord]] = [:]
        var scopeOrder: [String] = []
        var nextCounter: Int = 1
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Registers OCR text lines as `v1`, `v2`, ... handles bound to `(scope, rev, windowFrame)`.
    public func registerOCRHandles(
        scope: String,
        rev: Int,
        lines: [OCRTextLine],
        windowFrame: CGRect,
        regionFrame: CGRect? = nil
    ) -> [VisualHandleRecord] {
        let winRect = OverlayRect(windowFrame)
        let regRect = OverlayRect(regionFrame ?? windowFrame)
        return lock.withLock { state in
            let isNew = (state.byScope[scope] == nil)
            var map = state.byScope[scope] ?? [:]
            var created: [VisualHandleRecord] = []
            created.reserveCapacity(lines.count)
            for line in lines {
                let vref = "v\(state.nextCounter)"
                state.nextCounter += 1
                let rec = VisualHandleRecord(
                    vref: vref,
                    scope: scope,
                    rev: rev,
                    text: line.text,
                    normalizedBox: line.box,
                    windowFrameSnapshot: winRect,
                    regionFrameSnapshot: regRect,
                    source: "ocr"
                )
                map[vref] = rec
                created.append(rec)
            }
            if map.count > 400 {
                map = Dictionary(uniqueKeysWithValues: created.map { ($0.vref, $0) })
            }
            state.byScope[scope] = map
            Self.trackScopeAndEvictIfNeeded(&state, scope: scope, isNew: isNew)
            return created
        }
    }

    /// Registers Set-of-Mark grid cells (`g1`..`gN`) bound to `(scope, rev, windowFrame)`.
    public func registerSoMGridHandles(
        scope: String,
        rev: Int,
        cells: [(label: String, normalizedBox: [Double])],
        windowFrame: CGRect,
        regionFrame: CGRect? = nil
    ) -> [VisualHandleRecord] {
        let winRect = OverlayRect(windowFrame)
        let regRect = OverlayRect(regionFrame ?? windowFrame)
        return lock.withLock { state in
            let isNew = (state.byScope[scope] == nil)
            var map = state.byScope[scope] ?? [:]
            var created: [VisualHandleRecord] = []
            created.reserveCapacity(cells.count)
            for cell in cells {
                let rec = VisualHandleRecord(
                    vref: cell.label,
                    scope: scope,
                    rev: rev,
                    text: "SoM \(cell.label)",
                    normalizedBox: cell.normalizedBox,
                    windowFrameSnapshot: winRect,
                    regionFrameSnapshot: regRect,
                    source: "som_grid"
                )
                map[cell.label] = rec
                created.append(rec)
            }
            if map.count > 400 {
                map = Dictionary(uniqueKeysWithValues: created.map { ($0.vref, $0) })
            }
            state.byScope[scope] = map
            Self.trackScopeAndEvictIfNeeded(&state, scope: scope, isNew: isNew)
            return created
        }
    }

    public func resolve(vref: String, scope: String, currentRev: Int) -> Result<VisualHandleRecord, ExecutionErrorCode> {
        lock.withLock { state in
            guard let rec = state.byScope[scope]?[vref] else {
                return .failure(.notFound)
            }
            if rec.rev != currentRev {
                return .failure(.staleScope)
            }
            return .success(rec)
        }
    }

    public func invalidate(scope: String) {
        lock.withLock { state in
            _ = state.byScope.removeValue(forKey: scope)
            state.scopeOrder.removeAll { $0 == scope }
        }
    }

    private static func trackScopeAndEvictIfNeeded(_ state: inout State, scope: String, isNew: Bool) {
        guard isNew else { return }
        state.scopeOrder.append(scope)
        if state.scopeOrder.count > 64 {
            let evict = state.scopeOrder.count - 64
            for old in state.scopeOrder.prefix(evict) {
                state.byScope.removeValue(forKey: old)
            }
            state.scopeOrder.removeFirst(evict)
        }
    }
}

/// Phase 3 Retina / multi-display coordinate mapper with strict window-frame stability check.
public enum VisionCoordinateMapper {
    /// Converts a `VisualHandleRecord`'s Vision normalized box (bottom-left origin) into Quartz global top-left
    /// logical screen coordinates (matching `CGEvent` and multi-monitor `CGWindowBounds` regardless of Retina scale).
    /// Returns `.failure(.staleScope)` if the window moved or resized by more than 2.0 pt since capture.
    public static func mapToScreenPoint(
        handle: VisualHandleRecord,
        currentWindowFrame: CGRect
    ) -> Result<(point: CGPoint, screenRect: CGRect), ExecutionErrorCode> {
        let snap = handle.windowFrameSnapshot.cgRect
        let tolerance: CGFloat = 2.0
        if abs(currentWindowFrame.origin.x - snap.origin.x) > tolerance ||
            abs(currentWindowFrame.origin.y - snap.origin.y) > tolerance ||
            abs(currentWindowFrame.size.width - snap.size.width) > tolerance ||
            abs(currentWindowFrame.size.height - snap.size.height) > tolerance {
            return .failure(.staleScope)
        }
        guard handle.normalizedBox.count == 4 else {
            return .failure(.insufficientEvidence)
        }
        let nx = CGFloat(handle.normalizedBox[0])
        let ny = CGFloat(handle.normalizedBox[1])
        let nw = CGFloat(handle.normalizedBox[2])
        let nh = CGFloat(handle.normalizedBox[3])
        guard nw > 0, nh > 0 else {
            return .failure(.insufficientEvidence)
        }

        let reg = handle.regionFrameSnapshot.cgRect
        // Vision origin is bottom-left; Quartz global screen origin is top-left.
        let screenX = reg.origin.x + nx * reg.size.width
        let screenY = reg.origin.y + (1.0 - ny - nh) * reg.size.height
        let screenW = nw * reg.size.width
        let screenH = nh * reg.size.height
        let screenRect = CGRect(x: screenX, y: screenY, width: screenW, height: screenH)
        let center = CGPoint(x: screenRect.midX, y: screenRect.midY)
        return .success((point: center, screenRect: screenRect))
    }
}

/// Phase 3 100% sensitive-region & privacy-app capture guard (executed BEFORE any pixel capture).
public enum PrivacyGuard {
    private static let blockedOwnerKeywords: [String] = [
        "keychain access", "钥匙串访问",
        "passwords", "密码",
        "1password", "bitwarden", "keepass", "dashlane", "lastpass", "enpass", "authy",
        "securityagent", "coreservicesuiagent", "localauthentication"
    ]

    private static let blockedTitleKeywords: [String] = [
        "password", "passcode", "密码", "验证码", "otp", "2fa", "二次验证", "私钥", "助记词", "recovery key"
    ]

    public static func isPrivacyBlockedApp(ownerName: String?, windowTitle: String? = nil) -> Bool {
        if let owner = ownerName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !owner.isEmpty {
            for kw in blockedOwnerKeywords {
                if owner.contains(kw) { return true }
            }
        }
        if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !title.isEmpty {
            for kw in blockedTitleKeywords {
                if title.contains(kw) { return true }
            }
        }
        return false
    }

    /// Returns `true` if the AX tree contains any `AXSecureTextField` / sensitive node.
    public static func containsSensitiveField(in scan: AXScanTree) -> Bool {
        for node in scan.root.flatten() {
            if node.snapshot.isSensitive
                || node.snapshot.role == "AXSecureTextField"
                || node.snapshot.subrole == "AXSecureTextField" {
                return true
            }
        }
        return false
    }
}

public enum VisionInspectorError: Error, Sendable, Equatable {
    case ocrFailed(String)
    case captureUnavailable(String)
    case encodeFailed
}

public enum LocalVisionCaptureResult: Sendable, Equatable {
    case captured(image: CroppedRegionPayload, appName: String, windowTitle: String?)
    case permissionMissing
    case privacyBlocked(reason: String)
    case unavailable(reason: String)
}

/// On-device Vision OCR, Set-of-Mark (SoM) grid annotator, and bounded region crop helper for `inspect_region`.
/// Strictly local for OCR: uses macOS `VNRecognizeTextRequest` with zero network/cloud upload.
public enum VisionInspector {
    /// Runs local macOS Vision OCR (`zh-Hans` + `en-US`, accurate mode) on a cropped `CGImage`.
    /// Falls back to CPU-only mode automatically if Neural Engine/Metal XPC is restricted in a sandboxed environment.
    public static func recognizeText(in cgImage: CGImage) throws -> [OCRTextLine] {
        func performOCR(level: VNRequestTextRecognitionLevel, cpuOnly: Bool) throws -> [VNRecognizedTextObservation] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            if cpuOnly, let cpuDevice = MLComputeDevice.allComputeDevices.first(where: {
                if case .cpu = $0 { return true }
                return false
            }) {
                request.setComputeDevice(cpuDevice, for: .main)
            }
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            return request.results ?? []
        }

        let observations: [VNRecognizedTextObservation]
        do {
            observations = try performOCR(level: .accurate, cpuOnly: false)
        } catch {
            do {
                observations = try performOCR(level: .accurate, cpuOnly: true)
            } catch {
                do {
                    observations = try performOCR(level: .fast, cpuOnly: true)
                } catch let finalErr {
                    throw VisionInspectorError.ocrFailed(finalErr.localizedDescription)
                }
            }
        }
        var lines: [OCRTextLine] = []
        lines.reserveCapacity(observations.count)
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let bb = obs.boundingBox
            let roundedBox: [Double] = [
                (Double(bb.origin.x) * 1000).rounded() / 1000,
                (Double(bb.origin.y) * 1000).rounded() / 1000,
                (Double(bb.size.width) * 1000).rounded() / 1000,
                (Double(bb.size.height) * 1000).rounded() / 1000
            ]
            lines.append(OCRTextLine(
                text: trimmed,
                confidence: (Double(top.confidence) * 1000).rounded() / 1000,
                box: roundedBox
            ))
        }
        return lines
    }

    /// Overlays a numbered Set-of-Mark (`g1`..`gN`) grid onto a downscaled image and returns both the
    /// annotated image and each cell's Vision-normalized bounding box `[x, y, w, h]` (bottom-left origin).
    public static func drawSoMGrid(
        _ cgImage: CGImage,
        cols: Int = 4,
        rows: Int = 4,
        maxEdge: Int = 1024
    ) -> (annotated: CGImage, cells: [(label: String, normalizedBox: [Double])]) {
        let base = downscaleIfNeeded(cgImage, maxDimension: max(256, min(1024, maxEdge)))
        let w = base.width
        let h = base.height
        let safeCols = max(2, min(8, cols))
        let safeRows = max(2, min(8, rows))

        var cells: [(label: String, normalizedBox: [Double])] = []
        cells.reserveCapacity(safeCols * safeRows)
        let cellNormW = 1.0 / Double(safeCols)
        let cellNormH = 1.0 / Double(safeRows)

        for r in 0..<safeRows {
            for c in 0..<safeCols {
                let idx = r * safeCols + c + 1
                // Row 0 is top of image -> Vision y = 1.0 - (r + 1) * cellNormH
                let nx = (Double(c) * cellNormW * 1000).rounded() / 1000
                let ny = ((1.0 - Double(r + 1) * cellNormH) * 1000).rounded() / 1000
                let nw = (cellNormW * 1000).rounded() / 1000
                let nh = (cellNormH * 1000).rounded() / 1000
                cells.append((label: "g\(idx)", normalizedBox: [nx, ny, nw, nh]))
            }
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return (base, cells)
        }

        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Draw crisp grid lines
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.45, blue: 0.0, alpha: 0.55))
        ctx.setLineWidth(1.5)
        let cw = CGFloat(w) / CGFloat(safeCols)
        let ch = CGFloat(h) / CGFloat(safeRows)
        for c in 1..<safeCols {
            let x = CGFloat(c) * cw
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: CGFloat(h)))
        }
        for r in 1..<safeRows {
            let y = CGFloat(r) * ch
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: CGFloat(w), y: y))
        }
        ctx.strokePath()

        // Draw numbered pill badges in each cell's top-left corner (CGContext origin is bottom-left, matching Vision).
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 12, nil)
        for cell in cells {
            let x = CGFloat(cell.normalizedBox[0]) * CGFloat(w) + 4
            let yTop = (CGFloat(cell.normalizedBox[1]) + CGFloat(cell.normalizedBox[3])) * CGFloat(h) - 20
            let badgeRect = CGRect(x: x, y: max(2, yTop), width: 28, height: 16)
            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 0.78))
            ctx.fill(badgeRect)

            let attrStr = NSAttributedString(
                string: cell.label,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 0.88, blue: 0.35, alpha: 1)
                ]
            )
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: badgeRect.origin.x + 4, y: badgeRect.origin.y + 3)
            CTLineDraw(line, ctx)
        }

        return (ctx.makeImage() ?? base, cells)
    }

    /// Encodes a bounded PNG (downscaled to `maxDimension` in `256..1024`) for explicitly authorized `mode: "crop"`.
    public static func encodeCroppedPNG(_ cgImage: CGImage, maxDimension: Int = 1024) -> CroppedRegionPayload? {
        let clampedMax = max(256, min(1024, maxDimension))
        let targetImage = downscaleIfNeeded(cgImage, maxDimension: clampedMax)
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, targetImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        let raw = data as Data
        return CroppedRegionPayload(
            mimeType: "image/png",
            width: targetImage.width,
            height: targetImage.height,
            byteCount: raw.count,
            dataBase64: raw.base64EncodedString()
        )
    }

    /// Detects when an authorized window's AX tree is structurally empty/opaque (e.g., canvas/image/WebView without AX text),
    /// indicating `VISUAL_REQUIRED` so the caller may escalate to `inspect_region(mode: "ocr")`.
    public static func isVisualRequired(scan: AXScanTree) -> Bool {
        guard scan.isComplete else { return false }
        let nodes = scan.root.flatten()
        let meaningfulRoles: Set<String> = [
            "AXTextField", "AXTextArea", "AXStaticText", "AXButton",
            "AXLink", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXComboBox"
        ]
        for node in nodes {
            if meaningfulRoles.contains(node.snapshot.role) {
                return false
            }
            if let text = node.snapshot.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if node.snapshot.role != "AXWindow" {
                    return false
                }
            }
        }
        return true
    }

    /// Captures a specific authorized window (optionally cropped to `cropRect` in global screen coordinates)
    /// using macOS 15 `ScreenCaptureKit` (`SCScreenshotManager`). Returns `nil` if Screen Recording permission
    /// is missing or the window is no longer shareable.
    public static func captureWindowRegion(
        windowId: Int,
        windowFrame: CGRect?,
        cropRect: CGRect?
    ) -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else {
            return nil
        }
        let sem = DispatchSemaphore(value: 0)
        final class ImageBox: @unchecked Sendable { var image: CGImage? }
        let box = ImageBox()

        Task.detached(priority: .userInitiated) {
            defer { sem.signal() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let targetWin = content.windows.first(where: { Int($0.windowID) == windowId }) else {
                    return
                }
                let filter = SCContentFilter(desktopIndependentWindow: targetWin)
                let cfg = SCStreamConfiguration()
                let winBounds = targetWin.frame
                let backingScale: CGFloat = await MainActor.run {
                    let matching = NSScreen.screens.first(where: { $0.frame.intersects(winBounds) }) ?? NSScreen.main
                    return min(2.0, max(1.0, matching?.backingScaleFactor ?? 2.0))
                }
                cfg.width = max(1, Int((winBounds.width * backingScale).rounded()))
                cfg.height = max(1, Int((winBounds.height * backingScale).rounded()))
                cfg.showsCursor = false

                let fullImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                if let cropRect {
                    guard let wf = windowFrame ?? (winBounds.width > 0 ? winBounds : nil), wf.width > 0, wf.height > 0 else {
                        box.image = nil
                        return
                    }
                    let scaleX = CGFloat(fullImage.width) / wf.width
                    let scaleY = CGFloat(fullImage.height) / wf.height
                    let localRect = CGRect(
                        x: max(0, (cropRect.origin.x - wf.origin.x) * scaleX),
                        y: max(0, (cropRect.origin.y - wf.origin.y) * scaleY),
                        width: max(1, cropRect.size.width * scaleX),
                        height: max(1, cropRect.size.height * scaleY)
                    ).intersection(CGRect(x: 0, y: 0, width: fullImage.width, height: fullImage.height))
                    if !localRect.isNull, localRect.width >= 2, localRect.height >= 2,
                       let cropped = fullImage.cropping(to: localRect) {
                        box.image = cropped
                    } else {
                        // Never silently fall back to full-window capture when an explicit local ROI crop fails.
                        box.image = nil
                    }
                    return
                }
                box.image = fullImage
            } catch {
                box.image = nil
            }
        }

        _ = sem.wait(timeout: .now() + .seconds(3))
        return box.image
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Captures the current frontmost non-self window strictly for on-device MLX VLM inspection.
    /// Enforces `PrivacyGuard` (blocked password/auth apps + AXSecureTextField check) BEFORE capturing any pixels.
    public static func captureFrontmostWindowForLocalVision(
        ownPid: pid_t = getpid(),
        maxDimension: Int = 896
    ) -> LocalVisionCaptureResult {
        guard CGPreflightScreenCaptureAccess() else {
            return .permissionMissing
        }
        guard let targetWindow = AXProbe.listStandardWindows(limit: 12).first(where: { $0.ownerPid != ownPid }) else {
            return .unavailable(reason: "未找到当前前台窗口")
        }
        let axInspect = AXIsProcessTrusted()
            ? inspectFrontmostWindowPrivacyAndTitle(pid: targetWindow.ownerPid)
            : (title: nil, hasSecureField: false)
        if PrivacyGuard.isPrivacyBlockedApp(ownerName: targetWindow.ownerName, windowTitle: axInspect.title) {
            return .privacyBlocked(reason: "隐私护栏已拦截敏感应用画面")
        }
        if axInspect.hasSecureField {
            return .privacyBlocked(reason: "检测到密码/安全输入框，隐私护栏已拦截截屏")
        }
        guard let cgImage = captureWindowRegion(
            windowId: targetWindow.windowId,
            windowFrame: nil,
            cropRect: nil
        ) else {
            return .unavailable(reason: "无法捕获当前窗口画面")
        }
        guard let encoded = encodeCroppedPNG(cgImage, maxDimension: maxDimension) else {
            return .unavailable(reason: "窗口画面编码失败")
        }
        return .captured(image: encoded, appName: targetWindow.ownerName, windowTitle: axInspect.title)
    }

    private static func inspectFrontmostWindowPrivacyAndTitle(
        pid: pid_t,
        maxVisitedNodes: Int = 180
    ) -> (title: String?, hasSecureField: Bool) {
        let appEl = AXUIElementCreateApplication(pid)
        func copyElement(_ el: AXUIElement, _ attr: CFString) -> AXUIElement? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success,
                  let ref,
                  CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return (ref as! AXUIElement)
        }
        func copyString(_ el: AXUIElement, _ attr: CFString) -> String? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return nil }
            return ref as? String
        }
        func copyChildren(_ el: AXUIElement) -> [AXUIElement]? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else { return nil }
            return ref as? [AXUIElement]
        }

        guard let win = copyElement(appEl, kAXFocusedWindowAttribute as CFString)
            ?? copyElement(appEl, kAXMainWindowAttribute as CFString) else {
            return (nil, false)
        }
        let title = copyString(win, kAXTitleAttribute as CFString)
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var head = 0
        var visited = 0
        while head < queue.count && visited < maxVisitedNodes {
            let (el, depth) = queue[head]
            head += 1
            visited += 1
            let role = copyString(el, kAXRoleAttribute as CFString) ?? ""
            let subrole = copyString(el, kAXSubroleAttribute as CFString) ?? ""
            if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                return (title, true)
            }
            if depth < 7, let children = copyChildren(el) {
                for child in children.prefix(24) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return (title, false)
    }

    private static func downscaleIfNeeded(_ image: CGImage, maxDimension: Int) -> CGImage {
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = Double(maxDimension) / Double(longest)
        let newW = max(1, Int((Double(w) * scale).rounded()))
        let newH = max(1, Int((Double(h) * scale).rounded()))
        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: newW,
                height: newH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }
}

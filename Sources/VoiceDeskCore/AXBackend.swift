import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// Magic tag written to `CGEventField.eventSourceUserData` on VoiceDesk-synthesized mouse/scroll events
/// so the global human-takeover monitor never mistakes our own actions for user intervention.
public enum SyntheticEventTag {
    public static let userDataMagic: Int64 = 0x5644_534B_4155_544F
}

public final class AXElementBox: @unchecked Sendable {
    public let element: AXUIElement
    public init(_ element: AXUIElement) { self.element = element }
}

public struct ScopeRecord: Sendable {
    public let scopeId: String
    public let windowId: Int
    public let ownerPid: pid_t
    public let rev: Int
    public let access: ScopeAccessMode
    public let axWindow: AXElementBox?

    public init(
        scopeId: String,
        windowId: Int,
        ownerPid: pid_t,
        rev: Int,
        access: ScopeAccessMode = .write,
        axWindow: AXElementBox?
    ) {
        self.scopeId = scopeId
        self.windowId = windowId
        self.ownerPid = ownerPid
        self.rev = rev
        self.access = access
        self.axWindow = axWindow
    }
}

/// Thread-safe short-term scope handle & revision store (Appendix A1, A3, Phase 2 dual-window read/write isolation).
public final class ScopeStore: @unchecked Sendable {
    private struct MutableState {
        var records: [String: ScopeRecord] = [:]
        var observed: [String: [Int: ObservedEntry]] = [:]
        var scopeOrder: [String] = []
    }
    private struct ObservedEntry {
        let query: String
        let items: [[String: JSONValue]]
    }

    private let lock = NSLock()
    private var state = MutableState()
    private let maxScopes = 64

    public init() {}

    public func createScope(
        windowId: Int,
        ownerPid: pid_t,
        axWindow: AXElementBox?,
        access: ScopeAccessMode = .write
    ) -> ScopeRecord {
        let scopeId = "w_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        let rec = ScopeRecord(
            scopeId: scopeId,
            windowId: windowId,
            ownerPid: ownerPid,
            rev: 1,
            access: access,
            axWindow: axWindow
        )
        lock.lock()
        state.records[scopeId] = rec
        state.observed[scopeId] = [1: ObservedEntry(query: "*", items: [])]
        state.scopeOrder.append(scopeId)
        if state.scopeOrder.count > maxScopes {
            let evictCount = state.scopeOrder.count - maxScopes
            for oldId in state.scopeOrder.prefix(evictCount) {
                state.records.removeValue(forKey: oldId)
                state.observed.removeValue(forKey: oldId)
            }
            state.scopeOrder.removeFirst(evictCount)
        }
        lock.unlock()
        return rec
    }

    public func record(scopeId: String) -> ScopeRecord? {
        lock.lock()
        defer { lock.unlock() }
        return state.records[scopeId]
    }

    public func updateWindowElement(scopeId: String, box: AXElementBox) {
        lock.lock()
        defer { lock.unlock() }
        guard let old = state.records[scopeId] else { return }
        state.records[scopeId] = ScopeRecord(
            scopeId: old.scopeId,
            windowId: old.windowId,
            ownerPid: old.ownerPid,
            rev: old.rev,
            access: old.access,
            axWindow: box
        )
    }

    public func bumpRev(scopeId: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let old = state.records[scopeId] else { return 0 }
        let next = old.rev + 1
        state.records[scopeId] = ScopeRecord(
            scopeId: old.scopeId,
            windowId: old.windowId,
            ownerPid: old.ownerPid,
            rev: next,
            access: old.access,
            axWindow: old.axWindow
        )
        if state.observed[scopeId] == nil { state.observed[scopeId] = [:] }
        state.observed[scopeId]?.removeValue(forKey: next)
        return next
    }

    public func storeObserved(scopeId: String, rev: Int, query: String, items: [[String: JSONValue]]) {
        lock.lock()
        defer { lock.unlock() }
        if state.observed[scopeId] == nil { state.observed[scopeId] = [:] }
        state.observed[scopeId]?[rev] = ObservedEntry(query: query, items: items)
        if var byRev = state.observed[scopeId], byRev.count > 20 {
            let sortedKeys = byRev.keys.sorted()
            for k in sortedKeys.prefix(byRev.count - 20) {
                byRev.removeValue(forKey: k)
            }
            state.observed[scopeId] = byRev
        }
    }

    public func observedSnapshot(scopeId: String, rev: Int) -> (query: String, items: [[String: JSONValue]])? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = state.observed[scopeId]?[rev] else { return nil }
        return (entry.query, entry.items)
    }
}

public enum AXBackendError: Error, Sendable, Equatable {
    case scopeStale(String)
}

public enum SearchButtonResolution: Sendable, Equatable {
    case button(handle: String)
    case insufficientEvidence(String)
}

/// Backend abstraction so PlanExecutor can run against real macOS AX or deterministic in-memory test doubles.
public protocol ExecutionBackend: Sendable {
    func scanScope(scope: String, withinHandle: String?) throws -> AXScanTree
    func readSnapshot(forHandle handle: String, scope: String) -> AXNodeSnapshot?
    func isWindowFocused(scope: String) -> Bool
    func hasModalDialog(scope: String) -> Bool
    func setValue(handle: String, scope: String, text: String) -> Bool
    func press(handle: String, scope: String) -> Bool
    func resolveSearchSubmitButton(searchFieldHandle: String, scope: String) -> SearchButtonResolution

    /// Registers an event-driven wakeup callback for AX changes in `scope`. Returns an unregister closure or nil.
    func registerScopeEventWakeup(scope: String, onEvent: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?
    /// Returns screen-coordinate frame of an AX element handle in `scope`, if available.
    func elementFrame(handle: String, scope: String) -> CGRect?
    /// Captures a cropped `CGImage` for the authorized window or `ref` element in `scope`.
    func captureRegionImage(scope: String, ref: String?) -> CGImage?

    // Phase 2 & Phase 3 extensions (default implementations keep existing mock backends source-compatible):
    func scroll(scope: String, direction: ScrollDirection, amount: ScrollAmount, targetHandle: String?) -> Bool
    func clickAtScreenPoint(_ point: CGPoint) -> Bool
    func clickAtScreenPoint(_ point: CGPoint, clickType: ClickType) -> Bool
    func press(handle: String, scope: String, clickType: ClickType) -> Bool
    func setValue(handle: String, scope: String, text: String, replaceExisting: Bool) -> Bool
    func focusWindow(windowId: Int, pid: pid_t) -> Bool
    func windowFrame(scope: String) -> CGRect?
    func windowOwnerName(scope: String) -> String?
    func windowTitle(scope: String) -> String?
}

public extension ExecutionBackend {
    func registerScopeEventWakeup(scope: String, onEvent: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        nil
    }

    func elementFrame(handle: String, scope: String) -> CGRect? {
        nil
    }

    func captureRegionImage(scope: String, ref: String?) -> CGImage? {
        nil
    }

    func scroll(scope: String, direction: ScrollDirection, amount: ScrollAmount, targetHandle: String?) -> Bool {
        false
    }

    func clickAtScreenPoint(_ point: CGPoint) -> Bool {
        false
    }

    func clickAtScreenPoint(_ point: CGPoint, clickType: ClickType) -> Bool {
        clickAtScreenPoint(point)
    }

    func press(handle: String, scope: String, clickType: ClickType) -> Bool {
        press(handle: handle, scope: scope)
    }

    func setValue(handle: String, scope: String, text: String, replaceExisting: Bool) -> Bool {
        setValue(handle: handle, scope: scope, text: text)
    }

    func focusWindow(windowId: Int, pid: pid_t) -> Bool {
        false
    }

    func windowFrame(scope: String) -> CGRect? {
        nil
    }

    func windowOwnerName(scope: String) -> String? {
        nil
    }

    func windowTitle(scope: String) -> String? {
        nil
    }
}

/// Real macOS Accessibility backend.
/// Phase 1: AX queries, `AXUIElementSetAttributeValue`, `AXPress`.
/// Phase 2: Native `AXScrollArea` / bounded `CGEvent` scroll wheel.
/// Phase 3: Verified `vref`-mapped `CGEvent` click (never blind coordinates, never keystrokes or implicit clipboard).
public final class LiveAXBackend: ExecutionBackend, @unchecked Sendable {
    private struct HandleMaps {
        var byScope: [String: [String: AXElementBox]] = [:]
        var scopeOrder: [String] = []
    }

    private let scopeStore: ScopeStore
    private let eventWatcher: AXEventWatcher
    private let handleLock = NSLock()
    private var handleMaps = HandleMaps()
    private let handleSeqLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let manualAXEnabledPids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

    private let maxNodesPerScan = 1200
    private let maxDepth = 30
    private let scanBudgetNs: UInt64 = 1_000_000_000 // 1.0 s bounded scan budget

    public init(scopeStore: ScopeStore, eventWatcher: AXEventWatcher = AXEventWatcher()) {
        self.scopeStore = scopeStore
        self.eventWatcher = eventWatcher
    }

    /// Enables `AXManualAccessibility` on Chromium/Electron apps (Chrome, VS Code, Feishu, Slack, DSH)
    /// so web DOM controls become observable in AX scans. Cached per PID to avoid redundant IPC.
    private func enableManualAccessibilityIfNeeded(pid: pid_t, appElement: AXUIElement) {
        let shouldSet = manualAXEnabledPids.withLock { pids -> Bool in
            if pids.contains(pid) { return false }
            if pids.count > 128 { pids.removeAll(keepingCapacity: true) }
            pids.insert(pid)
            return true
        }
        if shouldSet {
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    // MARK: - Window resolution

    public func resolveWindowElement(windowId: Int, pid: pid_t) -> AXElementBox? {
        guard AXIsProcessTrusted() else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        enableManualAccessibilityIfNeeded(pid: pid, appElement: appEl)
        let targetBounds = Self.cgWindowBounds(windowId: windowId)

        for attempt in 0..<3 {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: 0.08 * Double(attempt))
            }
            var winsVal: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsVal)
            guard err == .success, let winsVal else { continue }

            var wins: [AXUIElement] = []
            if let direct = winsVal as? [AXUIElement] {
                wins = direct
            } else if let arr = Self.asCFArray(winsVal) {
                let count = CFArrayGetCount(arr)
                wins.reserveCapacity(count)
                for i in 0..<count {
                    if let item = CFArrayGetValueAtIndex(arr, i) {
                        let obj = Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(item)).takeUnretainedValue()
                        if let el = Self.asAXElement(obj) {
                            wins.append(el)
                        }
                    }
                }
            }
            guard !wins.isEmpty else { continue }

            if let targetBounds {
                func axFrame(_ win: AXUIElement) -> CGRect? {
                    guard let pos = Self.axPoint(win, kAXPositionAttribute),
                          let size = Self.axSize(win, kAXSizeAttribute) else { return nil }
                    return CGRect(origin: pos, size: size)
                }
                func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
                    let inter = a.intersection(b)
                    guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
                    let interArea = inter.width * inter.height
                    let unionArea = a.width * a.height + b.width * b.height - interArea
                    return unionArea > 0 ? interArea / unionArea : 0
                }
                let scored: [(win: AXUIElement, score: CGFloat)] = wins.compactMap { win in
                    var wpid: pid_t = 0
                    guard AXUIElementGetPid(win, &wpid) == .success, wpid == pid else { return nil }
                    guard let frame = axFrame(win) else { return nil }
                    return (win, iou(frame, targetBounds))
                }.sorted { $0.score > $1.score }

                if let best = scored.first, best.score >= 0.35 {
                    let secondScore = scored.count > 1 ? scored[1].score : 0
                    if best.score >= 0.98 || (best.score - secondScore) > 0.12 {
                        return AXElementBox(best.win)
                    }
                }
            }
            if wins.count == 1 {
                var wpid: pid_t = 0
                if AXUIElementGetPid(wins[0], &wpid) == .success, wpid == pid {
                    return AXElementBox(wins[0])
                }
            }
        }
        return nil
    }

    // MARK: - ExecutionBackend

    public func scanScope(scope: String, withinHandle: String?) throws -> AXScanTree {
        guard AXIsProcessTrusted() else {
            throw AXBackendError.scopeStale("Accessibility permission not granted")
        }
        guard let rec = scopeStore.record(scopeId: scope) else {
            throw AXBackendError.scopeStale("Unknown scope handle")
        }

        let startBox: AXElementBox
        if let withinHandle {
            guard let found = elementForHandle(withinHandle, scope: scope) else {
                throw AXBackendError.scopeStale("within handle expired or belongs to another scope")
            }
            startBox = found
        } else {
            guard let rootEl = rec.axWindow?.element ?? resolveWindowElement(windowId: rec.windowId, pid: rec.ownerPid)?.element else {
                throw AXBackendError.scopeStale("Bound window no longer accessible")
            }
            startBox = AXElementBox(rootEl)
            scopeStore.updateWindowElement(scopeId: scope, box: startBox)
        }

        let appEl = AXUIElementCreateApplication(rec.ownerPid)
        AXUIElementSetMessagingTimeout(appEl, 0.2)
        enableManualAccessibilityIfNeeded(pid: rec.ownerPid, appElement: appEl)
        AXUIElementSetMessagingTimeout(startBox.element, 0.2)

        if withinHandle == nil {
            guard let roleVal = Self.copyAttr(startBox.element, kAXRoleAttribute) as? String, roleVal == "AXWindow" else {
                throw AXBackendError.scopeStale("Bound window closed or identity changed")
            }
        }

        var budget = TraversalBudget(
            remainingNodes: maxNodesPerScan,
            maxDepth: maxDepth,
            deadlineNs: DispatchTime.now().uptimeNanoseconds &+ scanBudgetNs
        )
        var newHandles: [String: AXElementBox] = [:]
        let forcedRootHandle = withinHandle
        let root = buildTree(
            startBox.element,
            scope: scope,
            depth: 0,
            forcedHandle: forcedRootHandle,
            budget: &budget,
            newHandles: &newHandles
        )
        mergeHandles(newHandles, scope: scope)

        if withinHandle == nil {
            guard Self.copyAttr(startBox.element, kAXRoleAttribute) as? String == "AXWindow" else {
                throw AXBackendError.scopeStale("Window closed during scan")
            }
        }
        return AXScanTree(root: root, isComplete: budget.isComplete)
    }

    public func readSnapshot(forHandle handle: String, scope: String) -> AXNodeSnapshot? {
        guard let box = elementForHandle(handle, scope: scope) else { return nil }
        return Self.readAttributes(box.element)
    }

    public func isWindowFocused(scope: String) -> Bool {
        guard let rec = scopeStore.record(scopeId: scope), let win = rec.axWindow?.element else { return false }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.2)
        guard let focusedAppRef = Self.copyAttr(sysWide, kAXFocusedApplicationAttribute),
              let focusedAppEl = Self.asAXElement(focusedAppRef) else {
            return false
        }
        AXUIElementSetMessagingTimeout(focusedAppEl, 0.2)
        var focusedPid: pid_t = 0
        guard AXUIElementGetPid(focusedAppEl, &focusedPid) == .success, focusedPid == rec.ownerPid else {
            return false
        }
        if let minimized = Self.copyBool(win, kAXMinimizedAttribute), minimized {
            return false
        }
        let appEl = AXUIElementCreateApplication(rec.ownerPid)
        AXUIElementSetMessagingTimeout(appEl, 0.2)
        if let focusedWinRef = Self.copyAttr(appEl, kAXFocusedWindowAttribute),
           let focusedWin = Self.asAXElement(focusedWinRef) {
            if CFEqual(focusedWin, win) { return true }
        }
        return Self.copyBool(win, kAXFocusedAttribute) == true
    }

    public func hasModalDialog(scope: String) -> Bool {
        guard let rec = scopeStore.record(scopeId: scope), let win = rec.axWindow?.element else { return false }
        if Self.copyBool(win, kAXModalAttribute) == true { return true }
        if let sheetsVal = Self.copyAttr(win, "AXSheets"), let sheets = sheetsVal as? [AXUIElement], !sheets.isEmpty {
            return true
        }
        return false
    }

    public func setValue(handle: String, scope: String, text: String) -> Bool {
        setValue(handle: handle, scope: scope, text: text, replaceExisting: false)
    }

    public func setValue(handle: String, scope: String, text: String, replaceExisting: Bool) -> Bool {
        guard let box = elementForHandle(handle, scope: scope) else { return false }
        let err = AXUIElementSetAttributeValue(box.element, kAXValueAttribute as CFString, text as CFString)
        if err == .success {
            return true
        }
        // Fallback for Chromium/Electron rich-text or contenteditable inputs when explicit replace/fill is requested:
        // focus the verified element, select-all + paste via temporary pasteboard, and immediately restore prior clipboard.
        guard replaceExisting else { return false }
        _ = AXUIElementSetAttributeValue(box.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if let frame = verifiedElementCenterInWindow(handle: handle, scope: scope) {
            _ = clickAtScreenPoint(frame, clickType: .single)
            Thread.sleep(forTimeInterval: 0.03)
        }
        return pasteTextPreservingClipboard(text)
    }

    public func press(handle: String, scope: String) -> Bool {
        press(handle: handle, scope: scope, clickType: .single)
    }

    public func press(handle: String, scope: String, clickType: ClickType) -> Bool {
        guard let box = elementForHandle(handle, scope: scope) else { return false }
        if clickType == .single,
           Self.supportsAction(box.element, kAXPressAction),
           AXUIElementPerformAction(box.element, kAXPressAction as CFString) == .success {
            return true
        }
        // Verified AX-bounds center click fallback (for Web/Electron controls lacking kAXPressAction, or double/right click).
        guard let center = verifiedElementCenterInWindow(handle: handle, scope: scope) else {
            return false
        }
        return clickAtScreenPoint(center, clickType: clickType)
    }

    private func verifiedElementCenterInWindow(handle: String, scope: String) -> CGPoint? {
        guard let elemRect = elementFrame(handle: handle, scope: scope),
              elemRect.width >= 2, elemRect.height >= 2,
              let winRect = windowFrame(scope: scope),
              winRect.width >= 10, winRect.height >= 10 else {
            return nil
        }
        let center = CGPoint(x: elemRect.midX, y: elemRect.midY)
        guard winRect.insetBy(dx: -2, dy: -2).contains(center) else {
            return nil
        }
        return center
    }

    private func pasteTextPreservingClipboard(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)
        let savedChangeCount = pb.changeCount
        pb.clearContents()
        guard pb.setString(text, forType: .string) else { return false }
        let ourChangeCount = pb.changeCount

        guard let src = CGEventSource(stateID: .hidSystemState) else {
            if let savedString {
                pb.clearContents()
                pb.setString(savedString, forType: .string)
            }
            return false
        }
        // Keycode 0 = 'A', Keycode 9 = 'V' on macOS ANSI layout.
        let sendCmdKey: (CGKeyCode) -> Void = { keyCode in
            if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
                up.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        }
        sendCmdKey(0) // Cmd+A
        Thread.sleep(forTimeInterval: 0.025)
        sendCmdKey(9) // Cmd+V
        Thread.sleep(forTimeInterval: 0.055)

        if pb.changeCount == ourChangeCount {
            pb.clearContents()
            if let savedString, savedChangeCount != 0 {
                pb.setString(savedString, forType: .string)
            }
        }
        return true
    }

    /// Brings an authorized application window to the front and raises it via Accessibility.
    public func focusWindow(windowId: Int, pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return false
        }
        _ = app.activate(options: [.activateAllWindows])
        if let axWin = resolveWindowElement(windowId: windowId, pid: pid)?.element {
            _ = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            _ = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ 180_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// Phase 2 scroll: posts bounded synthetic `CGEvent` scroll wheel events at the authorized region center.
    public func scroll(scope: String, direction: ScrollDirection, amount: ScrollAmount, targetHandle: String?) -> Bool {
        guard scopeStore.record(scopeId: scope) != nil else { return false }
        let targetRect: CGRect?
        if let h = targetHandle, let frame = elementFrame(handle: h, scope: scope) {
            targetRect = frame
        } else {
            targetRect = windowFrame(scope: scope)
        }
        guard let rect = targetRect, rect.width > 0, rect.height > 0 else { return false }

        // Move pointer to center of the authorized scroll region and send scroll wheel event.
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let src = CGEventSource(stateID: .hidSystemState) else { return false }
        if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
            move.post(tap: .cghidEventTap)
        }
        let delta = amount.lineDelta
        let dy: Int32
        let dx: Int32
        switch direction {
        case .up: dy = delta; dx = 0
        case .down: dy = -delta; dx = 0
        case .left: dy = 0; dx = delta
        case .right: dy = 0; dx = -delta
        }
        guard let scrollEv = CGEvent(
            scrollWheelEvent2Source: src,
            units: .line,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            return false
        }
        scrollEv.location = center
        scrollEv.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
        scrollEv.post(tap: .cghidEventTap)
        return true
    }

    /// Phase 3 verified `vref` / AX-bounds click: posts a single/double/right click at Quartz global logical coordinates.
    public func clickAtScreenPoint(_ point: CGPoint) -> Bool {
        clickAtScreenPoint(point, clickType: .single)
    }

    public func clickAtScreenPoint(_ point: CGPoint, clickType: ClickType) -> Bool {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }
        move.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
        move.post(tap: .cghidEventTap)

        switch clickType {
        case .single:
            guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
                return false
            }
            down.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
            up.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true

        case .double:
            for clickCount in Int64(1)...Int64(2) {
                guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
                    return false
                }
                down.setIntegerValueField(.mouseEventClickState, value: clickCount)
                up.setIntegerValueField(.mouseEventClickState, value: clickCount)
                down.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
                up.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                if clickCount == 1 {
                    Thread.sleep(forTimeInterval: 0.03)
                }
            }
            return true

        case .right:
            guard let down = CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right),
                  let up = CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) else {
                return false
            }
            down.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
            up.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.userDataMagic)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true
        }
    }

    public func windowFrame(scope: String) -> CGRect? {
        guard let rec = scopeStore.record(scopeId: scope) else { return nil }
        if let win = rec.axWindow?.element,
           let pos = Self.axPoint(win, kAXPositionAttribute),
           let size = Self.axSize(win, kAXSizeAttribute),
           size.width > 0, size.height > 0 {
            return CGRect(origin: pos, size: size)
        }
        return Self.cgWindowBounds(windowId: rec.windowId)
    }

    public func windowOwnerName(scope: String) -> String? {
        guard let rec = scopeStore.record(scopeId: scope) else { return nil }
        if let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(rec.windowId)) as? [[String: Any]],
           let owner = raw.first?[kCGWindowOwnerName as String] as? String, !owner.isEmpty {
            return owner
        }
        return NSRunningApplication(processIdentifier: rec.ownerPid)?.localizedName
    }

    public func windowTitle(scope: String) -> String? {
        guard let rec = scopeStore.record(scopeId: scope),
              let win = rec.axWindow?.element else { return nil }
        return Self.copyString(win, kAXTitleAttribute)
    }

    public func resolveSearchSubmitButton(searchFieldHandle: String, scope: String) -> SearchButtonResolution {
        guard let fieldBox = elementForHandle(searchFieldHandle, scope: scope) else {
            return .insufficientEvidence("search field handle expired")
        }
        let fieldEl = fieldBox.element
        guard let fieldRole = Self.copyAttr(fieldEl, kAXRoleAttribute) as? String, fieldRole == "AXTextField" else {
            return .insufficientEvidence("submit target is not an AXTextField")
        }
        let fieldSubrole = Self.copyAttr(fieldEl, kAXSubroleAttribute) as? String

        var ancestor = Self.copyAttr(fieldEl, kAXParentAttribute)
        var depth = 0
        var searchLandmarkSeen = false

        while let parentRef = ancestor, depth < 5 {
            guard let parent = Self.asAXElement(parentRef) else { break }
            depth += 1

            let pRole = Self.copyAttr(parent, kAXRoleAttribute) as? String
            let pSubrole = Self.copyAttr(parent, kAXSubroleAttribute) as? String
            if pRole == "AXWindow" { break }

            if pSubrole == "AXLandmarkSearch" { searchLandmarkSeen = true }

            let eligibleContainer = (fieldSubrole == "AXSearchField")
                || pSubrole == "AXLandmarkSearch"
                || pRole == "AXForm"
                || searchLandmarkSeen

            if eligibleContainer {
                var buttons: [AXUIElement] = []
                collectButtons(in: parent, depth: 0, into: &buttons)
                let matching = buttons.filter { isSearchLabeledButton($0) }
                if matching.count == 1 {
                    let btn = matching[0]
                    guard Self.copyBool(btn, kAXEnabledAttribute) != false,
                          Self.supportsAction(btn, kAXPressAction) else {
                        return .insufficientEvidence("associated search button is disabled or not pressable")
                    }
                    let handle = registerHandle(btn, scope: scope)
                    return .button(handle: handle)
                }
                if matching.count > 1 {
                    return .insufficientEvidence("multiple candidate search buttons in the search region")
                }
            }

            ancestor = Self.copyAttr(parent, kAXParentAttribute)
        }

        return .insufficientEvidence("no unique associated search button found; Enter keystroke fallback is disabled")
    }

    public func registerScopeEventWakeup(scope: String, onEvent: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        guard let rec = scopeStore.record(scopeId: scope),
              let winBox = rec.axWindow else {
            return nil
        }
        guard let token = eventWatcher.register(pid: rec.ownerPid, element: winBox.element, onEvent: onEvent) else {
            return nil
        }
        let watcher = self.eventWatcher
        return {
            watcher.unregister(token)
        }
    }

    public func elementFrame(handle: String, scope: String) -> CGRect? {
        guard let box = elementForHandle(handle, scope: scope),
              let pos = Self.axPoint(box.element, kAXPositionAttribute),
              let size = Self.axSize(box.element, kAXSizeAttribute),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }

    public func captureRegionImage(scope: String, ref: String?) -> CGImage? {
        guard let rec = scopeStore.record(scopeId: scope) else { return nil }
        let winFrame = Self.cgWindowBounds(windowId: rec.windowId)
        let cropRect: CGRect?
        if let ref, !ref.isEmpty, ref != "window" {
            cropRect = elementFrame(handle: ref, scope: scope)
        } else {
            cropRect = nil
        }
        return VisionInspector.captureWindowRegion(
            windowId: rec.windowId,
            windowFrame: winFrame,
            cropRect: cropRect
        )
    }

    // MARK: - Private helpers

    private struct TraversalBudget {
        var remainingNodes: Int
        let maxDepth: Int
        let deadlineNs: UInt64
        var isComplete = true
    }

    private func nextMonotonicHandle() -> String {
        let seq = handleSeqLock.withLock { current -> UInt64 in
            current &+= 1
            return current
        }
        return "e_\(seq)"
    }

    private func buildTree(
        _ element: AXUIElement,
        scope: String,
        depth: Int,
        forcedHandle: String?,
        budget: inout TraversalBudget,
        newHandles: inout [String: AXElementBox]
    ) -> AXTreeNode {
        budget.remainingNodes -= 1
        let handle = forcedHandle ?? nextMonotonicHandle()
        newHandles[handle] = AXElementBox(element)

        let (maybeSnapshot, childElements, childrenReadIncomplete) = Self.readAttributesAndChildren(element)
        let snapshot = maybeSnapshot ?? AXNodeSnapshot(role: "AXUnknown")

        if depth >= budget.maxDepth {
            if !childElements.isEmpty || childrenReadIncomplete {
                budget.isComplete = false
            }
            return AXTreeNode(handle: handle, snapshot: snapshot, children: [])
        }
        if budget.remainingNodes <= 0 || DispatchTime.now().uptimeNanoseconds > budget.deadlineNs {
            budget.isComplete = false
            return AXTreeNode(handle: handle, snapshot: snapshot, children: [])
        }
        if childrenReadIncomplete {
            budget.isComplete = false
        }

        var childNodes: [AXTreeNode] = []
        childNodes.reserveCapacity(childElements.count)
        for child in childElements {
            if budget.remainingNodes <= 0 || DispatchTime.now().uptimeNanoseconds > budget.deadlineNs {
                budget.isComplete = false
                break
            }
            childNodes.append(buildTree(child, scope: scope, depth: depth + 1, forcedHandle: nil, budget: &budget, newHandles: &newHandles))
        }

        return AXTreeNode(handle: handle, snapshot: snapshot, children: childNodes)
    }

    private func mergeHandles(_ newHandles: [String: AXElementBox], scope: String) {
        handleLock.lock()
        defer { handleLock.unlock() }
        let isNewScope = (handleMaps.byScope[scope] == nil)
        var existing = handleMaps.byScope[scope] ?? [:]
        for (k, v) in newHandles { existing[k] = v }
        if existing.count > 10_000 {
            handleMaps.byScope[scope] = newHandles
        } else {
            handleMaps.byScope[scope] = existing
        }
        if isNewScope {
            handleMaps.scopeOrder.append(scope)
            if handleMaps.scopeOrder.count > 64 {
                let evictCount = handleMaps.scopeOrder.count - 64
                for oldScope in handleMaps.scopeOrder.prefix(evictCount) {
                    handleMaps.byScope.removeValue(forKey: oldScope)
                }
                handleMaps.scopeOrder.removeFirst(evictCount)
            }
        }
    }

    private func registerHandle(_ element: AXUIElement, scope: String) -> String {
        let handle = nextMonotonicHandle()
        mergeHandles([handle: AXElementBox(element)], scope: scope)
        return handle
    }

    private func elementForHandle(_ handle: String, scope: String) -> AXElementBox? {
        handleLock.lock()
        defer { handleLock.unlock() }
        return handleMaps.byScope[scope]?[handle]
    }

    private func collectButtons(in root: AXUIElement, depth: Int, into out: inout [AXUIElement]) {
        guard depth <= 8, out.count < 40 else { return }
        if depth > 0, let role = Self.copyAttr(root, kAXRoleAttribute) as? String, role == "AXButton" {
            out.append(root)
            return
        }
        guard let kids = Self.copyAttr(root, kAXChildrenAttribute) as? [AXUIElement] else { return }
        for kid in kids.prefix(40) {
            collectButtons(in: kid, depth: depth + 1, into: &out)
        }
    }

    private func isSearchLabeledButton(_ button: AXUIElement) -> Bool {
        let title = (Self.copyAttr(button, kAXTitleAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = (Self.copyAttr(button, kAXDescriptionAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = [title, desc].filter { !$0.isEmpty }
        for c in candidates {
            let low = c.lowercased()
            if c.contains("搜索") || c.contains("查询") || low.contains("search") {
                return true
            }
        }
        return false
    }

    private static func supportsAction(_ el: AXUIElement, _ action: String) -> Bool {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(el, &namesRef) == .success, let names = namesRef as? [String] else {
            return false
        }
        return names.contains(action)
    }

    private static func copyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var val: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &val)
        return err == .success ? val : nil
    }

    private static func copyBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        guard let v = copyAttr(el, attr) else { return nil }
        if let n = v as? NSNumber { return n.boolValue }
        return nil
    }

    private static func copyString(_ el: AXUIElement, _ attr: String) -> String? {
        guard let v = copyAttr(el, attr) else { return nil }
        if let s = v as? String { return s }
        if let attrStr = v as? NSAttributedString { return attrStr.string }
        return nil
    }

    private static func asAXElement(_ ref: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func asAXValue(_ ref: CFTypeRef) -> AXValue? {
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXValue.self)
    }

    private static func asCFArray(_ ref: CFTypeRef) -> CFArray? {
        guard CFGetTypeID(ref) == CFArrayGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: CFArray.self)
    }

    private static func axPoint(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        guard let v = copyAttr(el, attr), let axVal = asAXValue(v) else { return nil }
        var p = CGPoint.zero
        guard AXValueGetValue(axVal, .cgPoint, &p) else { return nil }
        return p
    }

    private static func axSize(_ el: AXUIElement, _ attr: String) -> CGSize? {
        guard let v = copyAttr(el, attr), let axVal = asAXValue(v) else { return nil }
        var s = CGSize.zero
        guard AXValueGetValue(axVal, .cgSize, &s) else { return nil }
        return s
    }

    private static let potentiallyEditableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"
    ]

    private static let batchSnapshotAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXValueAttribute,
        kAXPlaceholderValueAttribute,
        kAXEnabledAttribute,
        kAXFocusedAttribute,
        kAXSelectedAttribute,
        "AXBusy"
    ]

    private static let batchScanAttributes: [String] = batchSnapshotAttributes + [
        kAXChildrenAttribute
    ]

    private static func axErrorValue(_ ref: AnyObject) -> AXError? {
        guard let axVal = asAXValue(ref) else { return nil }
        guard AXValueGetType(axVal) == .axError else { return nil }
        var err: AXError = .success
        return AXValueGetValue(axVal, .axError, &err) ? err : nil
    }

    private static func decodeString(_ ref: AnyObject?) -> String? {
        guard let ref, axErrorValue(ref) == nil else { return nil }
        if let s = ref as? String { return s }
        if let attrStr = ref as? NSAttributedString { return attrStr.string }
        return nil
    }

    private static func decodeBool(_ ref: AnyObject?) -> Bool? {
        guard let ref, axErrorValue(ref) == nil else { return nil }
        if let n = ref as? NSNumber { return n.boolValue }
        return nil
    }

    private static func buildSnapshot(from rawValues: [AnyObject], element: AXUIElement) -> AXNodeSnapshot? {
        guard rawValues.count >= 9, let role = decodeString(rawValues[0]) else { return nil }
        let subrole = decodeString(rawValues[1])
        let title = decodeString(rawValues[2])
        let value = decodeString(rawValues[3])
        let placeholder = decodeString(rawValues[4])
        let enabled = decodeBool(rawValues[5])
        let focused = decodeBool(rawValues[6])
        let selected = decodeBool(rawValues[7])
        let busy = decodeBool(rawValues[8])

        let sensitive = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let editable: Bool?
        if sensitive {
            editable = false
        } else if potentiallyEditableRoles.contains(role) || focused == true {
            var settable = DarwinBoolean(false)
            let settableErr = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
            editable = (settableErr == .success) ? settable.boolValue : nil
        } else {
            editable = nil
        }

        return AXNodeSnapshot(
            role: role,
            subrole: subrole,
            title: title,
            value: value,
            text: AXNodeSnapshot.computeText(role: role, title: title, value: value),
            placeholder: placeholder,
            enabled: enabled,
            editable: editable,
            focused: focused,
            selected: selected,
            busy: busy,
            isSensitive: sensitive
        )
    }

    private static func readAttributesAndChildren(_ el: AXUIElement) -> (AXNodeSnapshot?, [AXUIElement], Bool) {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, batchScanAttributes as CFArray, [], &valuesRef)
        if err == .success, let arr = valuesRef as? [AnyObject], arr.count >= 10 {
            let snapshot = buildSnapshot(from: arr, element: el)
            let rawChildren = arr[9]
            if let childErr = axErrorValue(rawChildren) {
                let incomplete = (childErr != .attributeUnsupported && childErr != .noValue)
                return (snapshot, [], incomplete)
            }
            if let kids = rawChildren as? [AXUIElement] {
                return (snapshot, kids, false)
            }
            return (snapshot, [], false)
        }

        // Graceful fallback for apps that do not support AXUIElementCopyMultipleAttributeValues.
        let snapshot = readAttributesFallback(el)
        var childrenRef: CFTypeRef?
        let cErr = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef)
        if cErr == .success, let kids = childrenRef as? [AXUIElement] {
            return (snapshot, kids, false)
        }
        let incomplete = (cErr != .success && cErr != .attributeUnsupported && cErr != .noValue)
        return (snapshot, [], incomplete)
    }

    private static func readAttributes(_ el: AXUIElement) -> AXNodeSnapshot? {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, batchSnapshotAttributes as CFArray, [], &valuesRef)
        if err == .success, let arr = valuesRef as? [AnyObject], arr.count >= 9 {
            return buildSnapshot(from: arr, element: el)
        }
        return readAttributesFallback(el)
    }

    private static func readAttributesFallback(_ el: AXUIElement) -> AXNodeSnapshot? {
        guard let role = copyAttr(el, kAXRoleAttribute) as? String else { return nil }
        let subrole = copyAttr(el, kAXSubroleAttribute) as? String
        let title = copyString(el, kAXTitleAttribute)
        let value = copyString(el, kAXValueAttribute)
        let placeholder = copyString(el, kAXPlaceholderValueAttribute)
        let enabled = copyBool(el, kAXEnabledAttribute)
        let focused = copyBool(el, kAXFocusedAttribute)
        let selected = copyBool(el, kAXSelectedAttribute)
        let busy = copyBool(el, "AXBusy")

        let sensitive = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let editable: Bool?
        if sensitive {
            editable = false
        } else if potentiallyEditableRoles.contains(role) || focused == true {
            var settable = DarwinBoolean(false)
            let settableErr = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
            editable = (settableErr == .success) ? settable.boolValue : nil
        } else {
            editable = nil
        }

        return AXNodeSnapshot(
            role: role,
            subrole: subrole,
            title: title,
            value: value,
            text: AXNodeSnapshot.computeText(role: role, title: title, value: value),
            placeholder: placeholder,
            enabled: enabled,
            editable: editable,
            focused: focused,
            selected: selected,
            busy: busy,
            isSensitive: sensitive
        )
    }

    private static func cgWindowBounds(windowId: Int) -> CGRect? {
        guard let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
              let first = raw.first,
              let boundsDict = first[kCGWindowBounds as String] as? [String: Any] else {
            return nil
        }
        let x = (boundsDict["X"] as? NSNumber)?.doubleValue ?? 0
        let y = (boundsDict["Y"] as? NSNumber)?.doubleValue ?? 0
        let w = (boundsDict["Width"] as? NSNumber)?.doubleValue ?? 0
        let h = (boundsDict["Height"] as? NSNumber)?.doubleValue ?? 0
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

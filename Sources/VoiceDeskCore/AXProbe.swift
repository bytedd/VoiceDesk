import ApplicationServices
import CoreGraphics
import Foundation
import os

public struct VisibleWindowSummary: Sendable, Codable, Equatable {
    public let alias: String
    public let windowId: Int
    public let ownerPid: Int32
    public let ownerName: String
    public let layer: Int
}

public struct AXWorkloadMetrics: Sendable, Codable, Equatable {
    public let iterations: Int
    public let windowQueries: Int
    public let axAttributeReads: Int
    public let axTrusted: Bool
    public let p50QueryMs: Double
    public let p95QueryMs: Double
}

/// Scoped read-only macOS Accessibility & CoreGraphics window probe.
/// Zero side effects on initialization; never forces TCC dialogs automatically.
public enum AXProbe {
    /// Checks `AXIsProcessTrusted()` without prompting the user.
    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Shows macOS's Accessibility consent prompt only after an explicit user action.
    /// The caller must still open the Accessibility settings pane when this returns false,
    /// because macOS does not guarantee that its prompt remains visible for accessory apps.
    public static func requestAccessibilityPermission() -> Bool {
        // Use the documented key literal to avoid the C importer's non-Sendable global CFString variable.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private static let blockedSensitiveOwners: Set<String> = [
        "SecurityAgent",
        "Keychain Access",
        "钥匙串访问",
        "1Password",
        "Bitwarden",
        "Passwords",
        "密码",
        "CoreServicesUIAgent",
        "loginwindow"
    ]

    /// Lists visible standard windows (layer 0) without reading or persisting window titles or private content.
    public static func listStandardWindows(limit: Int = 24) -> [VisibleWindowSummary] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var results: [VisibleWindowSummary] = []
        results.reserveCapacity(min(limit, rawList.count))
        for entry in rawList {
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            guard let winId = (entry[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else {
                continue
            }
            let owner = (entry[kCGWindowOwnerName as String] as? String) ?? "UnknownApp"
            results.append(VisibleWindowSummary(
                alias: "win_\(winId)",
                windowId: winId,
                ownerPid: pid,
                ownerName: owner,
                layer: layer
            ))
            if results.count >= limit { break }
        }
        return results
    }

    /// Checks whether `windowId` is currently a visible standard layer-0 window that is neither VoiceDesk itself
    /// nor a protected security/password-manager window. Used for dynamic global Skydive leases.
    public static func isDynamicStandardWindowAuthorized(windowId: Int, excludingPid: pid_t = getpid()) -> Bool {
        guard let rawList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
              let entry = rawList.first else {
            return false
        }
        let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
        guard layer == 0 else { return false }
        guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              pid != excludingPid else {
            return false
        }
        let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
        if owner == "VoiceDesk" || blockedSensitiveOwners.contains(owner) {
            return false
        }
        return true
    }

    /// Reads current Quartz screen bounds for a specific `CGWindowID` (used for live annotation drift tracking).
    public static func windowBounds(windowId: Int) -> CGRect? {
        guard let rawList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
              let entry = rawList.first,
              let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
              rect.width > 0, rect.height > 0 else {
            return nil
        }
        return rect
    }

    /// Performs one bounded read-only AX tree sample across up to 3 on-screen apps to simulate realistic AX query load.
    public static func runSingleReadOnlySample() -> (windowsCount: Int, attrReads: Int, elapsedMs: Double) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let windows = listStandardWindows(limit: 12)
        var attrReads = 0
        let trusted = AXIsProcessTrusted()

        if trusted {
            var sampledPids = Set<Int32>()
            for w in windows {
                if sampledPids.contains(w.ownerPid) { continue }
                sampledPids.insert(w.ownerPid)
                let appEl = AXUIElementCreateApplication(w.ownerPid)
                AXUIElementSetMessagingTimeout(appEl, 0.15)
                var roleVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXRoleAttribute as CFString, &roleVal) == .success {
                    attrReads += 1
                }
                var winsVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsVal) == .success,
                   let axWins = winsVal as? [AXUIElement],
                   let firstWin = axWins.first {
                    attrReads += 1
                    attrReads += sampleChildren(of: firstWin, depth: 0, maxDepth: 2, remainingBudget: 16)
                }
                if sampledPids.count >= 3 { break }
            }
        } else {
            // Even when TCC Accessibility is not granted to the CLI runner, still query system-wide / own process attributes
            // so the CoreGraphics + HIServices IPC path is exercised during 0A contention measurement.
            let ownEl = AXUIElementCreateApplication(getpid())
            var roleVal: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(ownEl, kAXRoleAttribute as CFString, &roleVal)
            attrReads += 1
        }

        let endNs = DispatchTime.now().uptimeNanoseconds
        let elapsedMs = Double(endNs &- startNs) / 1_000_000.0
        return (windows.count, attrReads, elapsedMs)
    }

    private static func sampleChildren(of element: AXUIElement, depth: Int, maxDepth: Int, remainingBudget: Int) -> Int {
        guard depth <= maxDepth, remainingBudget > 0 else { return 0 }
        var reads = 0
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success {
            reads += 1
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success {
            reads += 1
        }
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRef) == .success {
            reads += 1
        }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success {
            reads += 1
        }
        guard depth < maxDepth else { return reads }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            reads += 1
            var left = remainingBudget - reads
            for child in children.prefix(4) {
                if left <= 0 { break }
                let sub = sampleChildren(of: child, depth: depth + 1, maxDepth: maxDepth, remainingBudget: left)
                reads += sub
                left -= sub
            }
        }
        return reads
    }
}

/// Runs continuous 25 ms-interval AX + CGWindow polling on a background queue during 0A concurrent-AX ASR benchmark.
public final class ConcurrentAXWorkload: Sendable {
    private struct State: Sendable {
        var running = false
        var iterations = 0
        var windowQueries = 0
        var axAttributeReads = 0
        var durationsMs: [Double] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func start(intervalMs: UInt64 = 25) {
        let alreadyRunning = state.withLock { s -> Bool in
            if s.running { return true }
            s.running = true
            s.iterations = 0
            s.windowQueries = 0
            s.axAttributeReads = 0
            s.durationsMs.removeAll(keepingCapacity: true)
            return false
        }
        if alreadyRunning { return }

        let workloadRef = self
        DispatchQueue.global(qos: .userInitiated).async { @Sendable in
            while workloadRef.isRunning() {
                let sample = AXProbe.runSingleReadOnlySample()
                workloadRef.record(sample: sample)
                Thread.sleep(forTimeInterval: Double(intervalMs) / 1000.0)
            }
        }
    }

    public func stop() -> AXWorkloadMetrics {
        let snap = state.withLock { s -> State in
            s.running = false
            return s
        }
        let sorted = snap.durationsMs.sorted()
        return AXWorkloadMetrics(
            iterations: snap.iterations,
            windowQueries: snap.windowQueries,
            axAttributeReads: snap.axAttributeReads,
            axTrusted: AXProbe.isAccessibilityTrusted(),
            p50QueryMs: percentile(sorted, p: 0.50),
            p95QueryMs: percentile(sorted, p: 0.95)
        )
    }

    private func isRunning() -> Bool {
        state.withLock { $0.running }
    }

    private func record(sample: (windowsCount: Int, attrReads: Int, elapsedMs: Double)) {
        state.withLock { s in
            s.iterations += 1
            s.windowQueries += sample.windowsCount
            s.axAttributeReads += sample.attrReads
            s.durationsMs.append(sample.elapsedMs)
        }
    }

    private func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let rank = max(1, Int(ceil(p * Double(sorted.count))))
        return sorted[min(rank - 1, sorted.count - 1)]
    }
}
